## folding.nim — indentation scopes: where a fold starts and ends, how deep a
## line is indented, and which scopes enclose a line.
##
## ONE RULE FOR EVERY CONSUMER. Before this module the same question had four
## answers: the core's `fold-all` (the NEXT line indented deeper, a tab
## counted as one column), the desktop's shared editor
## (`editor_dom_frame.isFoldable` / `foldEnd`: the next NON-BLANK line, a tab
## counted as four), the GPUI window's fold chevrons, indent guides and sticky
## scroll (the same rule again, re-implemented three times in
## `gpui/app/leaves.nim`). They disagreed at a blank line after a header and at
## any tab that did not start at column 0. The rule here is the desktop's,
## which is Monaco's indentation folding, because the desktop is the reference
## front end:
##
## * A line's INDENT is the column its first non-blank character starts at,
##   with tabs expanded to the next multiple of `policy.tabSize`
##   (`wrap.cellsOf`'s arithmetic). A blank line (only spaces and tabs) has no
##   indent: `-1`.
## * A line OPENS a scope when it is not blank and the next non-blank line is
##   indented deeper.
## * The scope it opens ENDS at the last line of the run below it that is
##   indented deeper — blank lines inside the run included, blank lines after
##   it left out.
##
## Lines are 0-based throughout. Pure: no clock, no I/O, no global. C and
## JavaScript backends.

import ./selection

type
  IndentScopes* = object
    ## The indent of every line of one document, computed once. Every query
    ## below is answered from it, so a renderer that asks about each visible
    ## line does not re-measure the document per line.
    indents: seq[int]
      ## `indents[i]` is line i's indent, `-1` for a blank line.

  FoldRange* = object
    ## The lines a fold at `head` hides: `[head + 1, last]`.
    head*, last*: int

func indentColumns*(line: string; policy = DefaultColumnPolicy): int =
  ## The column `line`'s first non-blank character starts at, or `-1` for a
  ## blank line. A tab advances to the next multiple of `policy.tabSize`; at
  ## `tabSize <= 0` a tab counts one column.
  result = 0
  for c in line:
    case c
    of ' ': inc result
    of '\t':
      if policy.tabSize > 0:
        result = (result div policy.tabSize + 1) * policy.tabSize
      else:
        inc result
    of '\r':
      discard
    else:
      return
  result = -1

func indentScopesOf*(lines: openArray[string];
                     policy = DefaultColumnPolicy): IndentScopes =
  result.indents = newSeq[int](lines.len)
  for i, l in lines:
    result.indents[i] = indentColumns(l, policy)

func lineCount*(s: IndentScopes): int = s.indents.len

func indentOf*(s: IndentScopes; line: int): int =
  ## Line `line`'s indent, `-1` for a blank line or a line out of range.
  if line < 0 or line >= s.indents.len: -1 else: s.indents[line]

# ---------------------------------------------------------------------------
# THE RULE, written once over any source of indents.
#
# `IndentScopes` measures a whole document up front. A renderer that asks
# about a few visible lines of a large document would rather measure lazily,
# so the rule is generic over anything with `lineCount(s)` and
# `indentOf(s, line)` (`-1` for blank) — the desktop's line index adapts to
# it in `editor_dom_frame`. One body, two ways of feeding it.
# ---------------------------------------------------------------------------

proc nextNonBlank[S](s: S; line: int): int =
  mixin indentOf, lineCount
  var i = line + 1
  while i < s.lineCount:
    if s.indentOf(i) >= 0: return i
    inc i
  -1

proc opensScope*[S](s: S; line: int): bool =
  ## Whether `line` is foldable: not blank, and the next non-blank line is
  ## indented deeper.
  mixin indentOf
  let own = s.indentOf(line)
  if own < 0: return false
  let n = s.nextNonBlank(line)
  n >= 0 and s.indentOf(n) > own

proc scopeEnd*[S](s: S; line: int): int =
  ## The last line of the scope `line` opens — `line` itself when it opens
  ## none (and for a blank line).
  mixin indentOf, lineCount
  result = line
  let own = s.indentOf(line)
  if own < 0: return
  var i = line + 1
  while i < s.lineCount:
    let w = s.indentOf(i)
    if w >= 0:
      if w <= own: break
      result = i
    inc i

proc foldableLines*[S](s: S): seq[int] =
  ## Every line that opens a scope, ascending.
  mixin lineCount
  for i in 0 ..< s.lineCount:
    if s.opensScope(i): result.add i

proc foldRangeAt*[S](s: S; head: int): FoldRange =
  FoldRange(head: head, last: s.scopeEnd(head))

proc hiddenRanges*[S](s: S; folded: openArray[int]):
    seq[tuple[first, last: int]] =
  ## The line ranges hidden by the folds whose heads are `folded`, merged and
  ## ascending. A head inside another fold's hidden range stays hidden with it;
  ## a head that opens no scope hides nothing.
  mixin lineCount
  var rs: seq[tuple[first, last: int]] = @[]
  for h in folded:
    if h < 0 or h >= s.lineCount: continue
    let e = s.scopeEnd(h)
    if e > h: rs.add (h + 1, e)
  for i in 1 ..< rs.len:
    var j = i
    while j > 0 and rs[j - 1].first > rs[j].first:
      swap(rs[j - 1], rs[j])
      dec j
  for r in rs:
    if result.len > 0 and r.first <= result[^1].last + 1:
      result[^1].last = max(result[^1].last, r.last)
    else:
      result.add r

func guideLevels*(s: IndentScopes; unitColumns: int;
                  first = 0; last = -1): seq[int] =
  ## How many indent guides each line of `[first, last]` draws (`last = -1`:
  ## to the end): its indent in units of `unitColumns`, and for a blank line
  ## the smaller of its nearest non-blank neighbours' (Monaco runs a block's
  ## guide through the blank lines inside it). Neighbours are looked for
  ## within `[first, last]` only, as a window that knows nothing beyond its
  ## rows would.
  let unit = max(1, unitColumns)
  let stop = if last < 0: s.indents.len - 1 else: min(last, s.indents.len - 1)
  if stop < first: return
  var own = newSeq[int](stop - first + 1)
  for i in first .. stop:
    let w = s.indents[i]
    own[i - first] = if w < 0: -1 else: w div unit
  result = newSeq[int](own.len)
  for i in 0 ..< own.len:
    if own[i] >= 0:
      result[i] = own[i]
    else:
      var above, below = 0
      for j in countdown(i - 1, 0):
        if own[j] >= 0:
          above = own[j]
          break
      for j in i + 1 ..< own.len:
        if own[j] >= 0:
          below = own[j]
          break
      result[i] = min(above, below)

proc enclosingScopes*[S](s: S; line: int): seq[int] =
  ## The heads of the scopes around `line`, innermost first — a scope `line`
  ## itself opens included. Sticky scroll pins these.
  mixin indentOf, lineCount
  if line < 0 or line >= s.lineCount: return
  var limit = high(int)
  if s.opensScope(line):
    result.add line
    limit = s.indentOf(line)
  else:
    var probe = line
    while probe >= 0 and s.indentOf(probe) < 0: dec probe
    if probe >= 0: limit = s.indentOf(probe)
  for j in countdown(line - 1, 0):
    let n = s.indentOf(j)
    if n < 0 or n >= limit: continue
    if s.opensScope(j) and s.scopeEnd(j) >= line:
      result.add j
      limit = n
    if n == 0: break
