## viewmodels/word_wrap_setting.nim — soft word wrap in the editor, as one
## shared value for every front end.
##
## Owns three things, so that the desktop (Monaco and the shared editor), the
## browser build, the terminal, the GPUI window and zgui agree:
##
## 1. **The configuration.** The `editor:` entry of the configuration file:
##
##        editor:
##          wordWrap: off               # off | on | wordWrapColumn | bounded
##          wordWrapColumn: 80
##          wordWrapPersistence: ephemeral   # ephemeral | persistent
##
##    The modes are VS Code's `editor.wordWrap` values: `on` wraps at the
##    view's width, `wordWrapColumn` at `wordWrapColumn`, `bounded` at the
##    smaller of the two. `wordWrapPersistence` decides what a toggle does
##    across a restart (codetracer-pm spec/GUI/Editor-Word-Wrap.md): an
##    `ephemeral` toggle lasts for the session, as it does in VS Code,
##    JetBrains IDEs, Zed, Vim and Emacs; a `persistent` one is remembered in
##    the native state root, as Sublime Text and Notepad++ remember it.
##
## 2. **The toggle.** `editor.toggle-word-wrap` (View > Word Wrap, the
##    palette's "View: Toggle Word Wrap", `Alt+Z` under CUA) flips the ACTIVE
##    FILE's wrap, as VS Code's toggle does: a file that wraps stops, a file
##    that does not wraps — at the configured mode when that mode wraps, else
##    at the view's width (`on`). A file nobody toggled follows the
##    configuration, so a changed default reaches it.
##
## 3. **The remembered document.** `<state root>/word-wrap`, one `<mode>\t<path>`
##    line per toggled file, written only while `wordWrapPersistence` is
##    `persistent` (`encodeWordWrapState` / `decodeWordWrapState`; the native
##    hosts' file is `host/word_wrap_preference`, the desktop's is
##    `index/word_wrap_state`). An ephemeral session neither reads nor writes
##    it, so switching to ephemeral takes effect at the next start without
##    deleting what a persistent session remembered.
##
## And the arithmetic every renderer shares: `wrapColumnsFor` (how many view
## columns a row holds under a mode) and `wrapRowsOf` (where one line's rows
## break, at word boundaries, through `editor/wrap.wrapLine`).
##
## Pure: no clock, no filesystem. C and JavaScript backends.

import std/[strutils, tables, algorithm]

import ../editor/wrap
import ../editor/word_classifier

export wrap.WrapSettings, wrap.DisplayRow

type
  WordWrapMode* = enum
    wwmOff = "off"
    wwmOn = "on"
      ## At the view's width.
    wwmColumn = "wordWrapColumn"
      ## At `wordWrapColumn`, whatever the view's width.
    wwmBounded = "bounded"
      ## At the smaller of the view's width and `wordWrapColumn`.

  WordWrapPersistence* = enum
    wwpEphemeral = "ephemeral"
      ## A toggle lasts until the window closes.
    wwpPersistent = "persistent"
      ## A toggle is remembered across restarts, per file.

  WordWrapSetting* = object
    mode*: WordWrapMode
    column*: int
    persistence*: WordWrapPersistence

  WordWrapState* = object
    ## One window's wrap: the configuration, and the files toggled away
    ## from it (absolute or project-relative paths, as the front end names
    ## its documents).
    setting*: WordWrapSetting
    toggled*: Table[string, WordWrapMode]
    revision*: int
      ## Bumped by every change, so a renderer can tell that it must re-wrap.

const
  EditorConfigBlock* = "editor"
  WordWrapKey* = "wordWrap"
  WordWrapColumnKey* = "wordWrapColumn"
  WordWrapPersistenceKey* = "wordWrapPersistence"
  DefaultWordWrapColumn* = 80
    ## VS Code's `editor.wordWrapColumn` default.
  MinWordWrapColumn* = 1
  DefaultWordWrapSetting* = WordWrapSetting(mode: wwmOff,
                                            column: DefaultWordWrapColumn,
                                            persistence: wwpEphemeral)
    ## Off, and a toggle is EPHEMERAL: the majority of the mainstream editors
    ## surveyed in Editor-Word-Wrap.md §2 forget a menu toggle at a restart.
  ToggleWordWrapOperation* = "editor.toggle-word-wrap"
  ToggleWordWrapAction* = "aToggleWordWrap"
    ## The menu's and the palette's `ClientAction` (`client_actions`).
  WordWrapMenuLabel* = "Word Wrap"
    ## View > Word Wrap, a toggle item with a checkmark.
  ToggleWordWrapLabel* = "View: Toggle Word Wrap"
    ## The command palette's entry, VS Code's title.
  WordWrapStateFileName* = "word-wrap"
    ## The remembered document's name in the native state root.

# ---------------------------------------------------------------------------
# The configuration
# ---------------------------------------------------------------------------

func parseWordWrapMode*(word: string): tuple[ok: bool; mode: WordWrapMode] =
  ## A mode by its word, in any letter case. `true` / `false` are `on` /
  ## `off` too, because YAML reads an unquoted `on` / `off` as a boolean.
  let w = word.strip.strip(chars = {'"', '\''}).toLowerAscii
  case w
  of "off", "false", "no": (true, wwmOff)
  of "on", "true", "yes": (true, wwmOn)
  of "wordwrapcolumn", "column": (true, wwmColumn)
  of "bounded": (true, wwmBounded)
  else: (false, wwmOff)

func parseWordWrapPersistence*(word: string):
    tuple[ok: bool; persistence: WordWrapPersistence] =
  case word.strip.strip(chars = {'"', '\''}).toLowerAscii
  of "ephemeral", "session": (true, wwpEphemeral)
  of "persistent", "remember", "remembered": (true, wwpPersistent)
  else: (false, wwpEphemeral)

func parseWordWrapColumn*(word: string): tuple[ok: bool; column: int] =
  try:
    let n = parseInt(word.strip.strip(chars = {'"', '\''}))
    if n >= MinWordWrapColumn: (true, n) else: (false, 0)
  except ValueError:
    (false, 0)

proc applyEntry*(s: var WordWrapSetting; key, value: string;
                 problems: var seq[string]) =
  ## One `editor:` entry. An unknown value leaves the setting as it was and
  ## adds one problem naming the entry and the value; an unknown key is not
  ## this module's (the block carries other editor settings).
  case key
  of WordWrapKey:
    let (ok, mode) = parseWordWrapMode(value)
    if ok: s.mode = mode
    else: problems.add "editor.wordWrap is off, on, wordWrapColumn or " &
                       "bounded, not '" & value & "'"
  of WordWrapColumnKey:
    let (ok, column) = parseWordWrapColumn(value)
    if ok: s.column = column
    else: problems.add "editor.wordWrapColumn is a positive number of " &
                       "columns, not '" & value & "'"
  of WordWrapPersistenceKey:
    let (ok, p) = parseWordWrapPersistence(value)
    if ok: s.persistence = p
    else: problems.add "editor.wordWrapPersistence is ephemeral or " &
                       "persistent, not '" & value & "'"
  else:
    discard

proc wordWrapSettingOfConfigText*(text: string): tuple[
    setting: WordWrapSetting; problems: seq[string]] =
  ## The `editor:` block of a configuration file's text (the native front
  ## ends read the file the desktop reads; the desktop reads the loaded
  ## configuration through `applyEntry`). A missing entry is the default.
  result.setting = DefaultWordWrapSetting
  var inBlock = false
  for raw in text.splitLines:
    var line = raw
    let hash = line.find(" #")
    if hash >= 0: line = line[0 ..< hash]
    if line.strip.len == 0 or line.strip.startsWith("#"):
      continue
    if line[0] notin {' ', '\t'}:
      inBlock = line.strip == EditorConfigBlock & ":"
      continue
    if not inBlock:
      continue
    let colon = line.find(':')
    if colon < 0:
      continue
    applyEntry(result.setting, line[0 ..< colon].strip,
               line[colon + 1 .. ^1].strip, result.problems)

# ---------------------------------------------------------------------------
# The toggle
# ---------------------------------------------------------------------------

func initWordWrapState*(setting = DefaultWordWrapSetting): WordWrapState =
  WordWrapState(setting: setting, toggled: initTable[string, WordWrapMode]())

func wraps*(mode: WordWrapMode): bool = mode != wwmOff

func modeFor*(s: WordWrapState; path: string): WordWrapMode =
  ## The mode `path` is drawn at: its toggle, else the configuration.
  s.toggled.getOrDefault(path, s.setting.mode)

func wrapsFor*(s: WordWrapState; path: string): bool = s.modeFor(path).wraps

func toggledMode*(s: WordWrapState; path: string): WordWrapMode =
  ## What a toggle of `path` turns it to: off when it wraps, else the
  ## configured mode when that wraps, else `on` (VS Code's
  ## `toggleWordWrap`).
  if s.modeFor(path).wraps: wwmOff
  elif s.setting.mode.wraps: s.setting.mode
  else: wwmOn

proc toggle*(s: var WordWrapState; path: string): WordWrapMode =
  ## Flip `path`'s wrap and answer its new mode. A toggle back to the
  ## configured mode forgets the file, so it follows the configuration again
  ## (and the remembered document does not keep a line saying the default).
  let next = s.toggledMode(path)
  if next == s.setting.mode: s.toggled.del(path)
  else: s.toggled[path] = next
  inc s.revision
  next

proc setMode*(s: var WordWrapState; path: string; mode: WordWrapMode) =
  if mode == s.setting.mode: s.toggled.del(path)
  else: s.toggled[path] = mode
  inc s.revision

proc setSetting*(s: var WordWrapState; setting: WordWrapSetting) =
  ## A reloaded configuration. Toggles stay (they are the user's choice for
  ## this session); one that now equals the default is dropped.
  s.setting = setting
  var same: seq[string] = @[]
  for path, mode in s.toggled:
    if mode == setting.mode: same.add path
  for p in same: s.toggled.del(p)
  inc s.revision

func remembers*(s: WordWrapState): bool =
  s.setting.persistence == wwpPersistent

# ---------------------------------------------------------------------------
# The remembered document
# ---------------------------------------------------------------------------

func encodeWordWrapState*(s: WordWrapState): string =
  ## `<mode>\t<path>` per toggled file, sorted by path so a rewrite of an
  ## unchanged state is the same bytes.
  var paths: seq[string] = @[]
  for p in s.toggled.keys: paths.add p
  paths.sort()
  for p in paths:
    result.add $s.toggled[p] & "\t" & p & "\n"

proc decodeWordWrapState*(text: string): tuple[
    ok: bool; toggled: Table[string, WordWrapMode]; message: string] =
  ## The remembered toggles. A line that is not `<mode>\t<path>` refuses the
  ## whole document BY NAME (the caller then runs the configuration and
  ## leaves the file as it is, the `keymap_preference` rule).
  result.ok = true
  result.toggled = initTable[string, WordWrapMode]()
  var n = 0
  for raw in text.splitLines:
    inc n
    if raw.strip.len == 0: continue
    let tab = raw.find('\t')
    if tab <= 0 or tab == raw.len - 1:
      return (false, initTable[string, WordWrapMode](),
              "line " & $n & " of the remembered word wrap is not " &
              "'<mode><TAB><path>': '" & raw & "'")
    let (ok, mode) = parseWordWrapMode(raw[0 ..< tab])
    if not ok:
      return (false, initTable[string, WordWrapMode](),
              "line " & $n & " of the remembered word wrap names no mode: '" &
              raw[0 ..< tab] & "'")
    result.toggled[raw[tab + 1 .. ^1]] = mode

proc restore*(s: var WordWrapState; toggled: Table[string, WordWrapMode]) =
  ## Lay the remembered toggles over the configuration (persistent mode
  ## only — the caller decides). A remembered line equal to the default is
  ## the default and is not kept.
  for path, mode in toggled:
    if mode != s.setting.mode: s.toggled[path] = mode
  inc s.revision

# ---------------------------------------------------------------------------
# The arithmetic every renderer shares
# ---------------------------------------------------------------------------

func wrapColumnsFor*(mode: WordWrapMode; viewColumns, column: int): int =
  ## How many view columns a display row holds: 0 for no wrap.
  case mode
  of wwmOff: 0
  of wwmOn: max(1, viewColumns)
  of wwmColumn: max(1, column)
  of wwmBounded: max(1, min(viewColumns, column))

func wrapColumnsFor*(s: WordWrapState; path: string; viewColumns: int): int =
  wrapColumnsFor(s.modeFor(path), viewColumns, s.setting.column)

func wrapSettingsFor*(columns: int; policy: ColumnPolicy): WrapSettings =
  ## The editing core's settings at `columns` (0 = no wrap), breaking at
  ## word boundaries, as every editor surveyed does by default.
  WrapSettings(wrapColumn: columns, policy: policy, breakAtWords: true)

proc wrapRowsOf*(text: string; columns: int; policy: ColumnPolicy;
                 line = 0; firstRow = 0; maxRows = high(int)): seq[DisplayRow] =
  ## One line's display rows at `columns` view columns (one row when
  ## `columns <= 0`), broken where `editor/wrap` breaks them, so a renderer
  ## and the display motions agree on every row.
  ##
  ## **A SCREEN ASKS FOR THE ROWS IT DRAWS.** `firstRow` and `maxRows` select
  ## rows `firstRow ..< firstRow + maxRows` of the line — the same rows, field
  ## for field, as the whole list holds there — and the line is measured only
  ## as far as they reach. Wrapping is greedy, so every row but the last of a
  ## prefix of the line that ends at a cut (`word_classifier.isClusterCut`)
  ## is a row of the whole line: the prefix is measured, doubled while it
  ## holds too few rows, and the whole line is measured only when the rows
  ## asked for reach its end. Drawing one screen of a one-megabyte line
  ## wrapped all of it, ~100 ms a frame.
  if maxRows <= 0 or firstRow < 0: return @[]
  let want = if maxRows > high(int) - firstRow: high(int) else: firstRow + maxRows
  # Past `text.len div columns` rows the first budget, `(want + 2) * columns`
  # bytes, already covers the whole line, so no prefix is tried; testing
  # that first is also what keeps the product from overflowing when a
  # caller passes a huge `maxRows`.
  if columns > 0 and want <= text.len div columns:
    var budget = max(1024, (want + 2) * columns)
    while budget < text.len:
      let cut = cutAtOrAfter(text, 0, text.len, budget)
      if cut >= text.len: break
      let rows = wrapLine(lineMetrics(text[0 ..< cut], policy), line, columns,
                          breakAtWords = true)
      if rows.len - 1 >= want: return rows[firstRow ..< want]
      budget = if budget > text.len div 2: text.len else: budget * 2
  let rows = wrapLine(lineMetrics(text, policy), line, columns,
                      breakAtWords = true)
  if firstRow == 0 and want >= rows.len: return rows
  if firstRow >= rows.len: return @[]
  rows[firstRow ..< min(rows.len, want)]

func rowOfByte*(rows: openArray[DisplayRow]; byteInLine: int): int =
  ## The index of the row that draws the character at `byteInLine` (a
  ## position at a row boundary belongs to the row it starts; the line's end
  ## to the last row).
  result = 0
  for i, r in rows:
    if byteInLine >= r.startByte: result = i
    else: break
