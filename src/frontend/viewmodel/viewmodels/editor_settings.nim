## viewmodels/editor_settings.nim — the editor's settings as ONE value, and
## the editing core's parameters derived from it.
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` §2.2 and gap G20: the
## editor's options used to arrive through three channels — the configuration
## file's `editor:` block (word wrap), the native layout preferences
## (`word-separators`, `:set`), and literals at the desktop's call sites — and
## each front end turned them into core parameters its own way. This module
## is where a front end gets them instead: it builds an `EditorSettings` from
## the sources it has, and asks this module for the core's parameters
## (`columnPolicyOf`, `wrapSettingsOf`, `applyTo`, `scrollMarginOf`).
##
## WHAT IS A SETTING HERE AND WHAT IS NOT YET. What the user can set is read
## from a source: the `editor` block of `config.toml` (word wrap through
## `word_wrap_setting`; `tabSize`, `insertSpaces`, `detectIndentation` and
## `cursorSurroundingLines` here) and `word-separators` (`layout_settings`).
## The other fields — continuation indent, the undo grouping window — are the
## core's parameters at the values every front end has run at; they are
## fields so that one place holds them, and so that becoming a user setting
## is a parse rule here rather than a change in each front end.
##
## Pure and testable as a headless core: no clock, no filesystem, no global.
## A default value builds with nothing (`defaultEditorSettings`), which is
## what StoryBook and the IsoNim Editor stories use. C and JavaScript
## backends.

import std/[strutils, tables]
import ../../../common/config_toml
import ../editor/[editor_state, history, selection, word_classifier, wrap]
import ./word_wrap_setting
import ./layout_settings

export WrapIndent

type
  EditorSettings* = object
    wordWrap*: WordWrapSetting
      ## `editor.wordWrap`, `editor.wordWrapColumn`,
      ## `editor.wordWrapPersistence` (Editor-Word-Wrap.md §4.1).
    wordSeparators*: string
      ## The characters that end a word for the pointer and the CUA word
      ## moves (Editor-Pane.md MC.3; `:set word-separators` natively).
    tabSize*: int
      ## Columns per tab stop: how a tab is DRAWN and measured, on every
      ## front end (Editor-Configuration-Options.md G1).
    indentUnit*: string
      ## What one level of indentation inserts: `tabSize` spaces, or a tab
      ## when `insertSpaces` is off (`editor.insertSpaces`).
    insertSpaces*: bool
      ## `editor.insertSpaces`.
    detectIndentation*: bool
      ## `editor.detectIndentation`: a document whose lines are consistently
      ## indented with tabs, or with a fixed number of spaces, is edited with
      ## that indent unit instead (`applyTo` with the document's text).
    scrollMargin*: int
      ## Lines kept between the caret and the viewport's edges
      ## (`editing_core.followedViewportTop`).
    wrapIndent*: WrapIndent
      ## Where a wrapped line's continuation rows start.
    undoGroupDelayMs*: int64
      ## The undo grouping window (`history.groupDelayMs`).

const
  DefaultTabSize* = 4
    ## VS Code's, Sublime Text's and JetBrains' default, and the column
    ## policy the editing core has always measured by
    ## (`selection.DefaultColumnPolicy`).

func defaultEditorSettings*(): EditorSettings =
  EditorSettings(wordWrap: DefaultWordWrapSetting,
                 wordSeparators: UsualWordSeparators,
                 tabSize: DefaultTabSize,
                 indentUnit: DefaultIndentUnit,
                 insertSpaces: true,
                 detectIndentation: true,
                 scrollMargin: 0,
                 wrapIndent: wiNone,
                 undoGroupDelayMs: NewGroupDelayMs)

func indentUnitOf*(tabSize: int; insertSpaces: bool): string =
  ## One level of indentation: `tabSize` spaces, or a tab.
  if insertSpaces: repeat(' ', max(1, tabSize)) else: "\t"

proc editorSettingsOfConfigText*(text: string;
                                 base = defaultEditorSettings()): tuple[
    settings: EditorSettings; problems: seq[string]] =
  ## `base` with the `editor` block of a configuration file's text
  ## (`config.toml`, or a legacy `.config.yaml`) laid over it: word wrap, tab
  ## size, indentation and the caret's scroll margin. A value of the wrong
  ## type or out of range is reported and the base value kept.
  result.settings = base
  let (ww, problems) = wordWrapSettingOfConfigText(text)
  result.settings.wordWrap = ww
  result.problems = problems
  var flat = initOrderedTable[string, TomlValue]()
  if isLikelyToml(text):
    let parsed = parseTomlConfig(text)
    if not parsed.ok:
      return
    for k, v in parsed.values: flat[k] = v
  else:
    flat = parseLegacyYamlToFlat(text)
  template intIn(key: string; lo, hi: int; target: untyped) =
    if flat.hasKey(key):
      let v = flat[key]
      if v.kind != tvInt or v.intVal < lo or v.intVal > hi:
        result.problems.add key & ": expected a number from " & $lo & " to " &
          $hi & ", found " & formatTomlValue(v)
      else:
        target = int(v.intVal)
  template boolOf(key: string; target: untyped) =
    if flat.hasKey(key):
      let v = flat[key]
      if v.kind != tvBool:
        result.problems.add key & ": expected true or false, found " &
          formatTomlValue(v)
      else:
        target = v.boolVal
  intIn("editor.tabSize", 1, 16, result.settings.tabSize)
  boolOf("editor.insertSpaces", result.settings.insertSpaces)
  boolOf("editor.detectIndentation", result.settings.detectIndentation)
  intIn("editor.cursorSurroundingLines", 0, 100, result.settings.scrollMargin)
  result.settings.indentUnit = indentUnitOf(result.settings.tabSize,
                                            result.settings.insertSpaces)

proc detectedIndentUnit*(text: string): string =
  ## The indent unit a document is consistently written with: "\t" when its
  ## indented lines start with tabs, N spaces when they start with spaces
  ## (N the most common step between successive indentation levels, 2..8),
  ## "" when the document does not say (too few indented lines, or mixed).
  var tabLines, spaceLines = 0
  var steps = initCountTable[int]()
  var prev = 0
  var lines = 0
  for line in text.splitLines():
    if lines > 2000: break
    inc lines
    if line.strip().len == 0: continue
    if line[0] == '\t':
      inc tabLines
      continue
    var n = 0
    while n < line.len and line[n] == ' ': inc n
    if n > 0: inc spaceLines
    let d = abs(n - prev)
    if d >= 2 and d <= 8: steps.inc d
    prev = n
  if tabLines >= 3 and tabLines > spaceLines * 2: return "\t"
  if spaceLines >= 3 and spaceLines > tabLines * 2 and steps.len > 0:
    return repeat(' ', steps.largest.key)
  ""

func withLayoutSettings*(s: EditorSettings;
                         layout: LayoutSettings): EditorSettings =
  ## `s` with the editor settings the native layout preferences carry.
  result = s
  if layout.wordSeparators.len > 0:
    result.wordSeparators = layout.wordSeparators

# ---------------------------------------------------------------------------
# The core's parameters
# ---------------------------------------------------------------------------

func columnPolicyOf*(s: EditorSettings;
                     ambiguous = DefaultColumnPolicy.ambiguous): ColumnPolicy =
  ## The column policy every motion measures and every front end draws by.
  ColumnPolicy(tabSize: s.tabSize, ambiguous: ambiguous)

func wrapSettingsOf*(s: EditorSettings; columns: int;
                     ambiguous = DefaultColumnPolicy.ambiguous): WrapSettings =
  ## The editing core's wrap settings at `columns` view columns (0 = no
  ## wrap): word breaks, as `word_wrap_setting.wrapSettingsFor`, plus the
  ## continuation indent.
  result = wrapSettingsFor(columns, s.columnPolicyOf(ambiguous))
  result.wrapIndent = s.wrapIndent

func scrollMarginOf*(s: EditorSettings): int = max(0, s.scrollMargin)

proc applyTo*(s: EditorSettings; st: var EditorState; documentText = "") =
  ## Put the settings that live on a document's state onto `st`: the indent
  ## unit (detected from `documentText` when `detectIndentation` is on and
  ## the document is consistent), the word separators and the undo grouping
  ## window.
  st.indentUnit = s.indentUnit
  if s.detectIndentation and documentText.len > 0:
    let detected = detectedIndentUnit(documentText)
    if detected.len > 0:
      st.indentUnit = detected
  st.wordSeparators = s.wordSeparators
  st.history.groupDelayMs = s.undoGroupDelayMs
