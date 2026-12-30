## viewmodels/editor_display.nim — what the editor's display options draw,
## decided once for every front end.
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` §8.1: line numbers
## (`editor.lineNumbers`), whitespace rendering (`editor.renderWhitespace`),
## the matching-bracket highlight (`editor.matchBrackets`) and the occurrence
## highlight (`editor.occurrencesHighlight`). Each front end draws what this
## module answers — a gutter label, a list of whitespace cells, byte ranges
## to tint — and decides nothing itself, so the terminal, GPUI, zgui and the
## desktop's shared editor show the same marks the desktop's Monaco does.
##
## Columns are VIEW columns at the document's policy (tabs expanded,
## `wrap.expandTabs`), 0-based; ranges are document byte offsets.
##
## Pure: no clock, no I/O. C and JavaScript backends.

import std/unicode
from std/strutils import find


import ../editor/[brackets, find_match, selection, word_classifier, wrap]
import ./editor_settings
import ../editing_core

export brackets.BracketPair

# ---------------------------------------------------------------------------
# Line numbers
# ---------------------------------------------------------------------------

func showsLineNumbers*(mode: LineNumbersMode): bool = mode != lnOff

func lineNumberLabel*(mode: LineNumbersMode; line, caretLine: int): string =
  ## The gutter's number for 1-based `line`: "" when numbers are off; under
  ## `relative` the distance from the caret's line, and the caret's line its
  ## own number (VS Code's rule; `caretLine <= 0` — no caret — gives every
  ## line its own number).
  case mode
  of lnOff: ""
  of lnOn: $line
  of lnRelative:
    if caretLine <= 0 or line == caretLine: $line
    else: $abs(line - caretLine)

# ---------------------------------------------------------------------------
# Whitespace
# ---------------------------------------------------------------------------

const
  SpaceGlyph* = "·"    ## ·, Monaco's
  TabGlyph* = "→"      ## →, Monaco's
  AsciiSpaceGlyph* = "."
  AsciiTabGlyph* = ">"

type
  WhitespaceMark* = object
    column*: int        ## view column of the blank's first cell
    cells*: int         ## its width (a tab: to the next tab stop)
    tab*: bool
    byteInLine*: int

func blankRuns(line: string): seq[tuple[a, b: int]] =
  var i = 0
  while i < line.len:
    if line[i] in {' ', '\t'}:
      var j = i
      while j < line.len and line[j] in {' ', '\t'}: inc j
      result.add (i, j)
      i = j
    else:
      inc i

func whitespaceMarks*(line: string; policy: ColumnPolicy;
                      mode: RenderWhitespace;
                      selectedColumns: openArray[tuple[a, b: int]] = []):
    seq[WhitespaceMark] =
  ## The blanks of one line (its own text, without the newline) that `mode`
  ## draws, at their view columns. `selectedColumns` holds the selection's
  ## 0-based view-column ranges `[a, b)` on the line (`rwSelection`; the
  ## front ends hold the selection as `editing_core.selectionCells`). VS
  ## Code's rules:
  ##
  ## * `boundary`: every blank except a single space with non-blank text on
  ##   both sides;
  ## * `trailing`: the blanks after the last non-blank character (all of a
  ##   blank line);
  ## * `selection`: the blanks inside a selected range.
  if mode == rwNone: return
  var last = line.len
  while last > 0 and line[last - 1] in {' ', '\t', '\r'}: dec last
  var col = 0
  var wanted: seq[bool] = newSeq[bool](line.len)
  for (a, b) in blankRuns(line):
    for i in a ..< b:
      wanted[i] =
        case mode
        of rwNone: false
        of rwAll: true
        of rwTrailing: i >= last
        of rwBoundary:
          not (b - a == 1 and line[i] == ' ' and a > 0 and b < line.len)
        of rwSelection: true   # decided by column below
  # Walk the line once for columns.
  for cl in graphemeClusters(line):
    let w = cellsOf(cl.text, col, policy)
    var inSelection = mode != rwSelection
    if not inSelection:
      for (sa, sb) in selectedColumns:
        if col >= sa and col < sb:
          inSelection = true
          break
    if cl.start < wanted.len and wanted[cl.start] and inSelection and
       cl.text in [" ", "\t"]:
      result.add WhitespaceMark(column: col, cells: max(1, w),
                                tab: cl.text == "\t", byteInLine: cl.start)
    col += w

func glyphOf*(m: WhitespaceMark; ascii = false): string =
  if m.tab: (if ascii: AsciiTabGlyph else: TabGlyph)
  else: (if ascii: AsciiSpaceGlyph else: SpaceGlyph)

# ---------------------------------------------------------------------------
# The matching-bracket highlight
# ---------------------------------------------------------------------------

func bracketHighlight*(doc: string; caret: int;
                       mode: MatchBrackets): BracketPair =
  ## The two brackets to box at `caret`: the bracket next to it and its
  ## partner (`brackets.bracketPairAt`), or — under `always`, when there is
  ## none — the innermost pair around it (`enclosingBracketPair`).
  case mode
  of mbNever: BracketPair()
  of mbNear: bracketPairAt(doc, caret)
  of mbAlways:
    let p = bracketPairAt(doc, caret)
    if p.found: p else: enclosingBracketPair(doc, caret)

# ---------------------------------------------------------------------------
# The occurrence highlight
# ---------------------------------------------------------------------------

func occurrenceRanges*(doc: string; caret: int; selectionEmpty: bool;
                       mode: OccurrencesHighlight;
                       separators = UsualWordSeparators;
                       windowFrom = 0; windowTo = -1): seq[tuple[a, b: int]] =
  ## The byte ranges of every occurrence of the word at the caret, within
  ## `[windowFrom, windowTo)` (`-1`: the document's end), the caret's own
  ## word included. Nothing while a selection is not empty (Monaco's
  ## selection highlight is a separate option), and nothing off a word.
  ## Matches are whole-word and case-sensitive, Monaco's
  ## `wordHighlighter` without a language service.
  if mode == ohOff or not selectionEmpty: return
  if caret < 0 or caret > doc.len: return
  var lineStart = caret
  while lineStart > 0 and doc[lineStart - 1] != '\n': dec lineStart
  var lineEnd = caret
  while lineEnd < doc.len and doc[lineEnd] != '\n': inc lineEnd
  let line = doc[lineStart ..< lineEnd]
  let c = wordClassifier(separators)
  let span = c.wordAtBoundary(line, caret - lineStart)
  if span.last <= span.first: return
  let word = line[span.first ..< span.last]
  # `wordAtBoundary` answers a blank or separator run off a word: no word.
  if c.classOf(runeAt(word, 0)) != wcRegular: return
  let stop = if windowTo < 0: doc.len else: min(windowTo, doc.len)
  let start = max(0, windowFrom)
  if stop <= start: return
  let opts = MatchOptions(caseSensitive: true, wholeWord: true, regex: false)
  for m in matchesOf(doc, literalPattern(word, opts), opts,
                     scope = @[MatchSpan(a: start, b: stop)]):
    result.add (m.a, m.b)

# ---------------------------------------------------------------------------
# On an editing document, in the cells every front end draws
# ---------------------------------------------------------------------------

proc displayLineText*(d: EditingDocument; line: int): string =
  ## 0-based `line`'s text alone, from the core's line index: the document
  ## is not split into lines for one cell.
  let doc = d.state.doc
  let start = d.lineStartOffset(line)
  var stop = doc.find('\n', start)
  if stop < 0: stop = doc.len
  doc[start ..< stop]

proc cellOf(d: EditingDocument; offset: int): tuple[line, column: int] =
  ## A byte offset as a 1-based line and 1-based view column of `d`: the
  ## position from the core's line index (`posOfOffset`, O(log n)) and the
  ## column from that one line's text.
  let p = d.posOfOffset(offset)
  let text = d.displayLineText(p.line)
  (p.line + 1, columnAt(text, min(p.column, text.len), d.viewPolicy) + 1)

proc bracketCellsOf*(d: EditingDocument;
                     mode: MatchBrackets): seq[tuple[line, column: int]] =
  ## The matching-bracket highlight's two cells for `d`'s main caret.
  let pair = bracketHighlight(d.state.doc, d.state.selection.mainRange.head,
                              mode)
  if pair.found:
    result.add d.cellOf(pair.a)
    result.add d.cellOf(pair.b)

proc occurrenceCellsOf*(d: EditingDocument; mode: OccurrencesHighlight;
                        firstLine, rows: int):
    seq[tuple[line, fromColumn, toColumn: int]] =
  ## The occurrence highlight on 1-based lines `firstLine ..< firstLine +
  ## rows`, as 1-based view-column ranges `[from, to)`.
  if mode == ohOff or rows <= 0: return
  let doc = d.state.doc
  # The window's byte range from the core's line index, not by splitting
  # the document into lines.
  # The core's index clamps a line past the end to the LAST line's start, so
  # a window that reaches the document's end stops at its end instead.
  let start = d.lineStartOffset(max(0, firstLine - 1))
  let past = max(0, firstLine - 1 + rows)
  let stop = if past >= d.lineCount: doc.len else: d.lineStartOffset(past)
  let r = d.state.selection.mainRange
  for (a, b) in occurrenceRanges(doc, r.head, r.isEmpty, mode,
                                 (if d.state.wordSeparators.len > 0:
                                    d.state.wordSeparators
                                  else: UsualWordSeparators),
                                 start, min(stop, doc.len)):
    let ca = d.cellOf(a)
    let cb = d.cellOf(b)
    if ca.line == cb.line:
      result.add (ca.line, ca.column, cb.column)
