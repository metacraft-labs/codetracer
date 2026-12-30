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
## WHAT IS A SETTING HERE AND WHAT IS NOT YET. Only what the user can already
## set is read from a source: the word-wrap keys of the `editor:` block
## (`word_wrap_setting`) and `word-separators` (`layout_settings`). The other
## fields — tab size, indent unit, scroll margin, continuation indent, the
## undo grouping window — are the core's parameters at the values every front
## end has run at; they are fields so that one place holds them, and so that
## becoming a user setting is a parse rule here rather than a change in each
## front end.
##
## Pure and testable as a headless core: no clock, no filesystem, no global.
## A default value builds with nothing (`defaultEditorSettings`), which is
## what StoryBook and the IsoNim Editor stories use. C and JavaScript
## backends.

import std/strutils

import ../editor/[editor_state, history, selection, word_classifier, wrap,
                  indent_detect]
import ./word_wrap_setting
import ./layout_settings
import ../editing_core

export WrapIndent

type
  LineNumbersMode* = enum
    ## `editor.lineNumbers` (VS Code's values; `interval` is not offered).
    lnOn = "on"
    lnOff = "off"
    lnRelative = "relative"
      ## Every line's distance from the caret's line; the caret's line shows
      ## its own number (VS Code's rule).

  RenderWhitespace* = enum
    ## `editor.renderWhitespace` (VS Code's values).
    rwNone = "none"
    rwBoundary = "boundary"
      ## Every blank except a single space between two non-blank characters.
    rwSelection = "selection"
      ## The blanks inside the selection. Monaco's default.
    rwTrailing = "trailing"
      ## The blanks after a line's last non-blank character.
    rwAll = "all"

  MatchBrackets* = enum
    ## `editor.matchBrackets` (Monaco's values).
    mbAlways = "always"
      ## The bracket next to the caret and its partner; when there is none,
      ## the innermost pair around the caret.
    mbNear = "near"
      ## Only the bracket next to the caret and its partner.
    mbNever = "never"

  OccurrencesHighlight* = enum
    ## `editor.occurrencesHighlight` (VS Code's values; `multiFile` is not
    ## offered).
    ohOff = "off"
    ohSingleFile = "singleFile"

  EditorSettings* = object
    wordWrap*: WordWrapSetting
      ## `editor.wordWrap`, `editor.wordWrapColumn`,
      ## `editor.wordWrapPersistence` (Editor-Word-Wrap.md §4.1).
    wordSeparators*: string
      ## The characters that end a word for the pointer and the CUA word
      ## moves (Editor-Pane.md MC.3; `:set word-separators` natively).
    tabSize*: int
      ## `editor.tabSize`: columns per tab stop, how a tab is DRAWN and
      ## measured on every front end (Editor-Configuration-Options.md G1),
      ## and the indent size when `insertSpaces`.
    insertSpaces*: bool
      ## `editor.insertSpaces`: Tab and indentation insert spaces.
    detectIndentation*: bool
      ## `editor.detectIndentation`: a document's own indentation decides
      ## `insertSpaces` and the size (`documentIndentation`).
    lineNumbers*: LineNumbersMode
    vimNumber*: bool
      ## Vim's `number` flag, which `editor.lineNumbers` cannot hold while it
      ## is `relative` (Vim's `number` and `relativenumber` are two flags):
      ## `:set nonu` on relative numbers stays relative, and a later
      ## `:set nornu` must then leave the numbers off, not on. Every other
      ## change of `lineNumbers` sets it (`on` / `relative`: true).
    renderWhitespace*: RenderWhitespace
    matchBrackets*: MatchBrackets
    occurrencesHighlight*: OccurrencesHighlight
    scrollMargin*: int
      ## `editor.cursorSurroundingLines`: lines kept between the caret and
      ## the viewport's edges (`editing_core.followedViewportTop`).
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
  ## The desktop editor's (Monaco's) defaults, which every front end matches.
  EditorSettings(wordWrap: DefaultWordWrapSetting,
                 wordSeparators: UsualWordSeparators,
                 tabSize: DefaultTabSize,
                 insertSpaces: true,
                 detectIndentation: true,
                 lineNumbers: lnOn,
                 vimNumber: true,
                 renderWhitespace: rwSelection,
                 matchBrackets: mbAlways,
                 occurrencesHighlight: ohSingleFile,
                 scrollMargin: 0,
                 wrapIndent: wiNone,
                 undoGroupDelayMs: NewGroupDelayMs)

const
  TabSizeKey* = "tabSize"
  InsertSpacesKey* = "insertSpaces"
  DetectIndentationKey* = "detectIndentation"
  CursorSurroundingLinesKey* = "cursorSurroundingLines"
  LineNumbersKey* = "lineNumbers"
  RenderWhitespaceKey* = "renderWhitespace"
  MatchBracketsKey* = "matchBrackets"
  OccurrencesHighlightKey* = "occurrencesHighlight"
  MinTabSize* = 1
  MaxTabSize* = 16
  MaxCursorSurroundingLines* = 100

func unquoted(word: string): string =
  word.strip.strip(chars = {'"', '\''})

func parseBool(word: string): tuple[ok, value: bool] =
  case unquoted(word).toLowerAscii
  of "true", "on", "yes": (true, true)
  of "false", "off", "no": (true, false)
  else: (false, false)

func parseIntIn(word: string; lo, hi: int): tuple[ok: bool; value: int] =
  try:
    let n = parseInt(unquoted(word))
    if n >= lo and n <= hi: (true, n) else: (false, 0)
  except ValueError:
    (false, 0)

func parseWord[T: enum](word: string; v: var T): bool =
  ## An enum value by its word, in any letter case.
  let w = unquoted(word).toLowerAscii
  for x in T:
    if ($x).toLowerAscii == w:
      v = x
      return true
  false

proc applyEditorEntry*(s: var EditorSettings; key, value: string;
                       problems: var seq[string]) =
  ## One `editor:` entry. An unknown value leaves the setting as it was and
  ## adds one problem naming the entry and the value; an unknown key is
  ## ignored (a newer release's key in an older one's hands).
  case key
  of TabSizeKey:
    let (ok, n) = parseIntIn(value, MinTabSize, MaxTabSize)
    if ok: s.tabSize = n
    else: problems.add "editor.tabSize is a number of columns from " &
                       $MinTabSize & " to " & $MaxTabSize & ", not '" & value & "'"
  of InsertSpacesKey:
    let (ok, b) = parseBool(value)
    if ok: s.insertSpaces = b
    else: problems.add "editor.insertSpaces is true or false, not '" & value & "'"
  of DetectIndentationKey:
    let (ok, b) = parseBool(value)
    if ok: s.detectIndentation = b
    else: problems.add "editor.detectIndentation is true or false, not '" &
                       value & "'"
  of CursorSurroundingLinesKey:
    let (ok, n) = parseIntIn(value, 0, MaxCursorSurroundingLines)
    if ok: s.scrollMargin = n
    else: problems.add "editor.cursorSurroundingLines is a number of lines " &
                       "from 0 to " & $MaxCursorSurroundingLines & ", not '" &
                       value & "'"
  of LineNumbersKey:
    # YAML 1.1 reads an unquoted `on` / `off` as a boolean.
    var m = s.lineNumbers
    let (isBool, b) = parseBool(value)
    if parseWord(value, m): s.lineNumbers = m
    elif isBool: s.lineNumbers = (if b: lnOn else: lnOff)
    else: problems.add "editor.lineNumbers is on, off or relative, not '" &
                       value & "'"
    s.vimNumber = s.lineNumbers != lnOff
  of RenderWhitespaceKey:
    var m = s.renderWhitespace
    if parseWord(value, m): s.renderWhitespace = m
    else: problems.add "editor.renderWhitespace is none, boundary, " &
                       "selection, trailing or all, not '" & value & "'"
  of MatchBracketsKey:
    var m = s.matchBrackets
    if parseWord(value, m): s.matchBrackets = m
    else: problems.add "editor.matchBrackets is always, near or never, not '" &
                       value & "'"
  of OccurrencesHighlightKey:
    var m = s.occurrencesHighlight
    let (isBool, b) = parseBool(value)
    if parseWord(value, m): s.occurrencesHighlight = m
    elif isBool: s.occurrencesHighlight = (if b: ohSingleFile else: ohOff)
    else: problems.add "editor.occurrencesHighlight is off or singleFile, " &
                       "not '" & value & "'"
  else:
    applyEntry(s.wordWrap, key, value, problems)

func blockIndentOf(line: string): string =
  ## `line`'s indentation.
  var j = 0
  while j < line.len and line[j] in {' ', '\t'}: inc j
  line[0 ..< j]

proc editorSettingsOfConfigText*(text: string;
                                 base = defaultEditorSettings()): tuple[
    settings: EditorSettings; problems: seq[string]] =
  ## `base` with the `editor:` block of a configuration file's text laid over
  ## it (the native front ends read the file the desktop reads; the desktop
  ## reads the loaded object through `applyEditorEntry`). Only the block's
  ## own keys count — the lines at its first child's indentation; a nested
  ## block's keys (`lowLevel:` and its children) are not editor keys.
  result.settings = base
  var inBlock = false
  var childIndent = ""
  for raw in text.splitLines:
    var line = raw
    let hash = line.find(" #")
    if hash >= 0: line = line[0 ..< hash]
    if line.strip.len == 0 or line.strip.startsWith("#"):
      continue
    if line[0] notin {' ', '\t'}:
      inBlock = line.strip == EditorConfigBlock & ":"
      childIndent = ""
      continue
    if not inBlock:
      continue
    let indent = blockIndentOf(line)
    if childIndent.len == 0: childIndent = indent
    if indent != childIndent:
      continue
    let colon = line.find(':')
    if colon < 0:
      continue
    let value = line[colon + 1 .. ^1].strip
    if value.len == 0:
      continue   # a nested block's header
    applyEditorEntry(result.settings, line[0 ..< colon].strip, value,
                     result.problems)

# ---------------------------------------------------------------------------
# `:set` — the Vim spellings the user approved, and the settings' own names
# ---------------------------------------------------------------------------

type
  EditorSetOutcome* = object
    handled*: bool
      ## The word names an editor setting (else it is another table's).
    ok*: bool
    key*: string
      ## The `editor:` key it set, for the configuration writer.
    value*: string
      ## The value written, as the configuration file spells it.
    message*: string

proc applySetWord*(s: var EditorSettings; word: string;
                   value = ""): EditorSetOutcome =
  ## One `:set` item, as `:set tabstop=8`, `:set nonumber`, `:set rnu` or
  ## `:set tab-size 8` give it (`word` with any `no` prefix, `value` after an
  ## `=` or a space). The Vim spellings are the ones the user approved
  ## (Editor-Configuration-Options.md §8.1): `tabstop` / `ts`, `expandtab` /
  ## `et`, `scrolloff` / `so`, `number` / `nu`, `relativenumber` / `rnu`.
  ## `number` and `relativenumber` combine as Vim's do: either on shows
  ## numbers, `relativenumber` on makes them relative.
  var w = word.strip
  var negated = false
  if w.startsWith("no") and w notin ["no"]:
    let rest = w[2 .. ^1]
    if rest in ["expandtab", "et", "number", "nu", "relativenumber", "rnu"]:
      negated = true
      w = rest
  if w.endsWith("!"):
    w = w[0 ..< w.len - 1]
  result.handled = true
  var problems: seq[string]
  template setKey(k, v: string) =
    let value = v
    result.key = k
    result.value = value
    applyEditorEntry(s, k, value, problems)
    result.ok = problems.len == 0
    result.message = if result.ok: "editor." & k & " = " & value
                     else: problems[0]
  case w
  of "tabstop", "ts", "tab-size":
    setKey(TabSizeKey, value)
  of "expandtab", "et":
    setKey(InsertSpacesKey, (if negated: "false" else: "true"))
  of "insert-spaces":
    setKey(InsertSpacesKey, value)
  of "detect-indentation":
    setKey(DetectIndentationKey, value)
  of "scrolloff", "so", "cursor-surrounding-lines":
    setKey(CursorSurroundingLinesKey, value)
  of "number", "nu":
    let relative = s.lineNumbers == lnRelative
    let next =
      if relative: lnRelative
      elif negated: lnOff
      else: lnOn
    setKey(LineNumbersKey, $next)
    s.vimNumber = not negated
  of "relativenumber", "rnu":
    let number = s.vimNumber
    let next =
      if not negated: lnRelative
      elif s.lineNumbers != lnRelative: s.lineNumbers
      elif number: lnOn
      else: lnOff
    setKey(LineNumbersKey, $next)
    s.vimNumber = number
  of "line-numbers":
    setKey(LineNumbersKey, value)
  of "render-whitespace":
    setKey(RenderWhitespaceKey, value)
  of "match-brackets":
    setKey(MatchBracketsKey, value)
  of "occurrences-highlight":
    setKey(OccurrencesHighlightKey, value)
  else:
    result.handled = false

# ---------------------------------------------------------------------------
# A document's indentation
# ---------------------------------------------------------------------------

type
  DocumentIndentation* = object
    policy*: ColumnPolicy
      ## The columns the document is measured and drawn in.
    indentUnit*: string
      ## What one level inserts.
    detected*: bool

proc documentIndentation*(s: EditorSettings; lines: openArray[string];
                          ambiguous = DefaultColumnPolicy.ambiguous):
    DocumentIndentation =
  ## The tab size and indent unit a document opens with: the settings, or —
  ## with `detectIndentation` — what the document itself uses
  ## (`indent_detect`). As in Monaco, a detected space indent of N also makes
  ## the tab size N.
  var spaces = s.insertSpaces
  var size = s.tabSize
  if s.detectIndentation:
    let d = detectIndentation(lines, s.tabSize, s.insertSpaces)
    if d.detected:
      spaces = d.insertSpaces
      size = d.size
      result.detected = true
  result.policy = ColumnPolicy(tabSize: size, ambiguous: ambiguous)
  result.indentUnit = if spaces: repeat(' ', size) else: "\t"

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

func indentUnitOf*(s: EditorSettings): string =
  ## What one level of indentation inserts, before any detection.
  if s.insertSpaces: repeat(' ', s.tabSize) else: "\t"

proc applyTo*(s: EditorSettings; st: var EditorState) =
  ## Put the settings that live on a document's state onto `st`: the indent
  ## unit, the word separators and the undo grouping window.
  st.indentUnit = s.indentUnitOf
  st.wordSeparators = s.wordSeparators
  st.history.groupDelayMs = s.undoGroupDelayMs

func indentationSampleOf*(s: EditorSettings; text: string): seq[string] =
  ## The lines indentation detection reads from a document's `text`: at most
  ## its first `MaxLinesScanned`, cut from the text without splitting the
  ## rest, and none with `detectIndentation` off.
  if not s.detectIndentation: return
  var start = 0
  while start <= text.len and result.len < MaxLinesScanned:
    var stop = text.find('\n', start)
    if stop < 0: stop = text.len
    result.add text[start ..< stop]
    start = stop + 1

proc configureDocument*(s: EditorSettings; d: var EditingDocument) =
  ## A document opened (or re-opened) under `s`: its column policy and
  ## indent unit (`documentIndentation`), then `applyTo`'s state settings.
  ## The wrap column and the display-vertical rule are the front end's and
  ## are kept.
  ##
  ## Detection reads `indentationSampleOf`: at most the document's first
  ## `MaxLinesScanned` lines, and none with `detectIndentation` off, so a
  ## large file opens at the cost of its head.
  let head = s.indentationSampleOf(d.state.doc)
  let oldTab = d.settings.policy.tabSize
  let ind = s.documentIndentation(head, d.settings.policy.ambiguous)
  s.applyTo(d.state)
  d.state.indentUnit = ind.indentUnit
  d.settings.policy = ind.policy
  # The per-line widths were measured at the old tab stops: a tab-indented
  # line is wider or narrower now, so the next `contentCols` re-measures.
  if ind.policy.tabSize != oldTab:
    d.widths.valid = false

# ---------------------------------------------------------------------------
# Writing one key into the configuration file's text
# ---------------------------------------------------------------------------

func yamlScalar(value: string): string =
  ## `value` as the file spells it: numbers and true/false bare, every other
  ## word quoted, so YAML 1.1 cannot read `on` / `off` as a boolean.
  if value in ["true", "false"]: return value
  var digits = value.len > 0
  for c in value:
    if c notin {'0' .. '9'}: digits = false
  if digits: value else: "\"" & value & "\""

func withoutComment(line: string): string =
  ## `line` without a trailing ` # comment`, as the reader drops it
  ## (`editorSettingsOfConfigText`).
  let hash = line.find(" #")
  if hash >= 0: line[0 ..< hash] else: line

func editorKeyEdit*(text, key, value: string): tuple[
    ok: bool; text, problem: string] =
  ## `text` (a configuration file's) with `editor.<key>` set to `value` —
  ## the pure, comment-preserving edit the configuration writer is handed
  ## (CodeTracer-Configuration.md §4).
  ##
  ## * The block's header is found as the reader finds it: `editor:`, with
  ##   any trailing ` # comment`.
  ## * The block's own keys are the lines at its first child's indentation:
  ##   an existing `key:` there is replaced in place, keeping any trailing
  ##   ` # comment`, and a value written on the lines below it (`key:` then
  ##   an indented `on`) goes with it. A missing key is added after the
  ##   block's last line at that indentation — after a nested sub-block such
  ##   as `lowLevel:`, never inside it.
  ## * A file with no `editor:` key gains the block at its end.
  ## * An `editor:` whose value is on its own line (a flow mapping,
  ##   `editor: {tabSize: 2}`) is NOT edited: a second `editor:` key would
  ##   make the file invalid YAML, which the desktop refuses whole. The text
  ##   comes back unchanged, `ok` false, and `problem` says why.
  ## * A CRLF file stays CRLF.
  ##
  ## Nothing else in the text changes.
  let nl = if "\r\n" in text: "\r\n" else: "\n"
  var lines: seq[string] = @[]
  for raw in text.split('\n'):
    lines.add(if raw.len > 0 and raw[^1] == '\r': raw[0 ..< ^1] else: raw)
  var outp: seq[string] = @[]
  var inBlock = false
  var blockFound = false
  var done = false
  var lastInBlock = -1
  var childIndent = ""
  var droppingValue = false
    ## The replaced key's value continued on the lines below it.
  template insertMissing() =
    if inBlock and not done and lastInBlock >= 0:
      outp.insert((if childIndent.len > 0: childIndent else: "  ") & key &
                  ": " & yamlScalar(value), lastInBlock + 1)
      done = true
  for raw in lines:
    let stripped = raw.strip
    if raw.len > 0 and raw[0] notin {' ', '\t'} and not stripped.startsWith("#"):
      insertMissing()
      droppingValue = false
      let code = raw.withoutComment.strip
      if code.startsWith(EditorConfigBlock & ":") and
         code.len > EditorConfigBlock.len + 1:
        return (false, text, "the configuration's `" & EditorConfigBlock &
                ":` is written on one line (" & code & "), not as a block; " &
                "editor." & key & " was not written")
      inBlock = code == EditorConfigBlock & ":"
      childIndent = ""
      if inBlock: blockFound = true
      outp.add raw
      if inBlock: lastInBlock = outp.len - 1
      continue
    if inBlock and stripped.len > 0 and not stripped.startsWith("#"):
      let indent = blockIndentOf(raw)
      if childIndent.len == 0: childIndent = indent
      if droppingValue:
        if indent.len > childIndent.len:
          continue
        droppingValue = false
      let colon = raw.find(':')
      if indent == childIndent and colon > 0 and
         raw[0 ..< colon].strip == key and not done:
        var hash = raw.find(" #", colon)
        let rest = (if hash >= 0: raw[colon + 1 ..< hash]
                    else: raw[colon + 1 .. ^1]).strip
        if hash >= 0:
          while hash > colon + 1 and raw[hash - 1] in {' ', '\t'}: dec hash
        let comment = if hash >= 0: raw[hash .. ^1] else: ""
        outp.add indent & key & ": " & yamlScalar(value) & comment
        done = true
        droppingValue = rest.len == 0
        lastInBlock = outp.len - 1
        continue
      outp.add raw
      lastInBlock = outp.len - 1
      continue
    outp.add raw
  insertMissing()
  if not blockFound:
    while outp.len > 0 and outp[^1].len == 0: outp.setLen(outp.len - 1)
    if outp.len > 0: outp.add ""
    outp.add EditorConfigBlock & ":"
    outp.add "  " & key & ": " & yamlScalar(value)
    outp.add ""
  (true, outp.join(nl), "")

func withEditorKey*(text, key, value: string): string =
  ## `editorKeyEdit`'s text: the edited file, or `text` unchanged when the
  ## edit is refused.
  editorKeyEdit(text, key, value).text

proc runEditorSetLine*(s: var EditorSettings; line: string): tuple[
    handled: bool; outcomes: seq[EditorSetOutcome]] =
  ## A whole `:set` line (with or without the leading `:`) when its first item
  ## names an editor setting: `:set ts=8 noet`, `:set relativenumber`,
  ## `:set tab-size 2`. Each item is applied in order and answered; a line
  ## whose first item is not an editor setting is not handled, and goes to
  ## the front end's other `:set` table (`layout_settings`).
  var text = line.strip
  if text.startsWith(":"): text = text[1 .. ^1].strip
  var words = text.splitWhitespace()
  if words.len < 2 or words[0] notin ["set", "se"]: return
  words = words[1 .. ^1]
  var i = 0
  while i < words.len:
    var w = words[i]
    var value = ""
    let eq = w.find('=')
    if eq > 0:
      value = w[eq + 1 .. ^1]
      w = w[0 ..< eq]
    elif i + 1 < words.len and w in ["tab-size", "insert-spaces",
        "detect-indentation", "cursor-surrounding-lines", "line-numbers",
        "render-whitespace", "match-brackets", "occurrences-highlight"]:
      value = words[i + 1]
      inc i
    var probe = s
    let o = probe.applySetWord(w, value)
    if not o.handled:
      if i == 0: return
      result.outcomes.add EditorSetOutcome(handled: false, ok: false,
        message: "unknown editor setting '" & w & "'")
    else:
      discard s.applySetWord(w, value)
      result.outcomes.add o
    inc i
  result.handled = true

func describe*(outcomes: openArray[EditorSetOutcome]): string =
  ## One status line for a `:set` line's outcomes.
  for o in outcomes:
    if result.len > 0: result.add "; "
    result.add o.message
