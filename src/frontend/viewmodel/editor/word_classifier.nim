## word_classifier.nim — the word a pointer selects, from
## `editor.wordSeparators` (Editor-Pane.md MC.3).
##
## This is deliberately not the editing core's `CharCat`, which drives the
## `group-*` motions and `select-inner-word`. `CharCat` calls every
## non-alphanumeric other than `_` "other"; the pointer's word is Monaco's
## three classes, so `€` and `λ` are regular here, and the separator set is a
## user setting that the desktop hands to Monaco unchanged. The three
## front-ends agree because this file transcribes the one algorithm Monaco
## runs: `WordOperations.word`, `_doFindPreviousWordOnLine` and
## `_doFindNextWordOnLine` of `common/cursor/cursorWordOperations.js` at the
## bundled 0.54.0. `test_plat70g_word_oracle` runs the real Monaco code against
## this one at every caret boundary of its corpus.
##
## Everything here is a function of one line, in byte columns of that line. A
## grapheme cluster has the class of its first code point, and the scans walk
## clusters, so a selection can never split one.
##
## **A WORD MOTION READS A WINDOW OF THE LINE, NOT THE LINE.** `Ctrl+Left` and
## `Ctrl+Right` need the clusters from the caret to the word they land on, so
## `wordStartLeftOf` and `wordEndRightOf` segment a window of
## `WordWindowBytes` either side of the caret, cut where no cluster can
## straddle the cut (`isClusterCut`), and widen it fourfold only when a scan
## runs into a cut that is not the line's own edge. On a one-megabyte line the
## motion copied and segmented the whole line, 120 ms a press. The answer is
## the whole-line answer: a window whose edges are cuts holds exactly the
## line's clusters between them, and a scan that never reaches an open edge
## sees what it would have seen on the line.

import std/[options, unicode]

import isonim_tui/text/width

const
  UsualWordSeparators* = "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?"
    ## `USUAL_WORD_SEPARATORS` of Monaco's `core/wordHelper.js`, the default
    ## of the `editor.wordSeparators` setting.

type
  WordClass* = enum
    wcRegular
    wcWhitespace
    wcSeparator

  WordClassifier* = object
    separators*: string
    runes: seq[Rune]

  WordKind = enum
    wkNone
    wkRegular
    wkSeparator

  ClusterClass = object
    start, stop: int
    cls: WordClass

  FoundWord = object
    ## Cluster indices: `first` is the first cluster, `last` one past the end.
    first, last: int
    kind: WordKind
    nextClass: WordClass
      ## Monaco's `nextCharClass`: the class of the cluster the scan stopped
      ## at — the one BEFORE the word for `previousWord`, AFTER it for
      ## `nextWord` — and whitespace when the scan ran off the line.

  LineSpan* = object
    ## Byte columns of one line, `[first, last)`.
    first*, last*: int

func wordClassifier*(separators = UsualWordSeparators): WordClassifier =
  WordClassifier(separators: separators, runes: toRunes(separators))

func classOf*(c: WordClassifier; r: Rune): WordClass =
  ## Space and tab are the only whitespace, as `WordCharacterClassifier` sets
  ## them; they win over a separator list that names them, because Monaco
  ## sets them last.
  if r == Rune(0x20) or r == Rune(0x09):
    wcWhitespace
  elif r in c.runes:
    wcSeparator
  else:
    wcRegular

func clustersOf(c: WordClassifier; line: string): seq[ClusterClass] =
  for cluster in graphemeClusters(line):
    result.add ClusterClass(start: cluster.start, stop: cluster.stop,
                            cls: c.classOf(runeAt(cluster.text, 0)))

func clusterAtOrBefore(cl: openArray[ClusterClass]; byteCol: int): int =
  ## The cluster boundary at or before `byteCol`, as a cluster index;
  ## `cl.len` at or past the end of the line.
  for i in 0 ..< cl.len:
    if cl[i].stop > byteCol:
      return i
  cl.len

func endOfWord(cl: openArray[ClusterClass]; kind: WordKind; start: int): int =
  for i in start ..< cl.len:
    case cl[i].cls
    of wcWhitespace: return i
    of wcSeparator:
      if kind == wkRegular: return i
    of wcRegular:
      if kind == wkSeparator: return i
  cl.len

func startOfWord(cl: openArray[ClusterClass]; kind: WordKind;
                 start: int): int =
  for i in countdown(start, 0):
    case cl[i].cls
    of wcWhitespace: return i + 1
    of wcSeparator:
      if kind == wkRegular: return i + 1
    of wcRegular:
      if kind == wkSeparator: return i + 1
  0

func previousWord(cl: openArray[ClusterClass]; at: int): Option[FoundWord] =
  var kind = wkNone
  for i in countdown(at - 1, 0):
    case cl[i].cls
    of wcRegular:
      if kind == wkSeparator:
        return some FoundWord(first: i + 1, last: endOfWord(cl, kind, i + 1),
                              kind: kind, nextClass: cl[i].cls)
      kind = wkRegular
    of wcSeparator:
      if kind == wkRegular:
        return some FoundWord(first: i + 1, last: endOfWord(cl, kind, i + 1),
                              kind: kind, nextClass: cl[i].cls)
      kind = wkSeparator
    of wcWhitespace:
      if kind != wkNone:
        return some FoundWord(first: i + 1, last: endOfWord(cl, kind, i + 1),
                              kind: kind, nextClass: cl[i].cls)
  if kind != wkNone:
    return some FoundWord(first: 0, last: endOfWord(cl, kind, 0), kind: kind,
                          nextClass: wcWhitespace)

func nextWord(cl: openArray[ClusterClass]; at: int): Option[FoundWord] =
  var kind = wkNone
  for i in at ..< cl.len:
    case cl[i].cls
    of wcRegular:
      if kind == wkSeparator:
        return some FoundWord(first: startOfWord(cl, kind, i - 1), last: i,
                              kind: kind, nextClass: cl[i].cls)
      kind = wkRegular
    of wcSeparator:
      if kind == wkRegular:
        return some FoundWord(first: startOfWord(cl, kind, i - 1), last: i,
                              kind: kind, nextClass: cl[i].cls)
      kind = wkSeparator
    of wcWhitespace:
      if kind != wkNone:
        return some FoundWord(first: startOfWord(cl, kind, i - 1), last: i,
                              kind: kind, nextClass: cl[i].cls)
  if kind != wkNone:
    return some FoundWord(first: startOfWord(cl, kind, cl.len - 1),
                          last: cl.len, kind: kind, nextClass: wcWhitespace)

func byteAt(cl: openArray[ClusterClass]; i: int; line: string): int =
  if i >= cl.len: line.len else: cl[i].start

func wordAtBoundary*(c: WordClassifier; line: string; byteCol: int): LineSpan =
  ## A press at caret boundary `byteCol`: `WordOperations.word(…, false)`.
  ## A regular word touching the boundary, the previous one first; otherwise
  ## everything between the neighbouring words, so whitespace, indentation and
  ## a run of separators select themselves and an empty line selects nothing.
  let cl = c.clustersOf(line)
  let at = cl.clusterAtOrBefore(byteCol)
  let prev = cl.previousWord(at)
  let next = cl.nextWord(at)
  if prev.isSome and prev.get.kind == wkRegular and prev.get.first <= at and
     at <= prev.get.last:
    return LineSpan(first: cl.byteAt(prev.get.first, line),
                    last: cl.byteAt(prev.get.last, line))
  if next.isSome and next.get.kind == wkRegular and next.get.first <= at and
     at <= next.get.last:
    return LineSpan(first: cl.byteAt(next.get.first, line),
                    last: cl.byteAt(next.get.last, line))
  # Inside a run of separators the previous word ends after the next one starts,
  # and Monaco's `Range` constructor puts the two columns in order.
  let a = if prev.isSome: cl.byteAt(prev.get.last, line) else: 0
  let b = if next.isSome: cl.byteAt(next.get.first, line) else: line.len
  LineSpan(first: min(a, b), last: max(a, b))

func wordAtCell*(c: WordClassifier; line: string; byteCol: int): LineSpan =
  ## A press that names a CELL rather than a boundary, the terminal without
  ## DECSET 1016: the regular word, the whitespace gap or the separator run
  ## holding the cell's character. A single separator selects itself here,
  ## which is the one place cell and pixel input differ (MC.3). Past the end of
  ## the line it is the boundary rule.
  let cl = c.clustersOf(line)
  let at = cl.clusterAtOrBefore(byteCol)
  if at >= cl.len:
    return c.wordAtBoundary(line, line.len)
  let cls = cl[at].cls
  var first = at
  while first > 0 and cl[first - 1].cls == cls:
    dec first
  var last = at + 1
  while last < cl.len and cl[last].cls == cls:
    inc last
  LineSpan(first: cl.byteAt(first, line), last: cl.byteAt(last, line))

func wordExtensionAt*(c: WordClassifier; line: string; byteCol: int): LineSpan =
  ## Where a by-word drag may land at `byteCol`, `WordOperations.word(…, true)`
  ## before its anchor test: the regular word the boundary is strictly INSIDE,
  ## otherwise the boundary itself.
  let cl = c.clustersOf(line)
  let at = cl.clusterAtOrBefore(byteCol)
  let prev = cl.previousWord(at)
  let next = cl.nextWord(at)
  if prev.isSome and prev.get.kind == wkRegular and prev.get.first < at and
     at < prev.get.last:
    return LineSpan(first: cl.byteAt(prev.get.first, line),
                    last: cl.byteAt(prev.get.last, line))
  if next.isSome and next.get.kind == wkRegular and next.get.first < at and
     at < next.get.last:
    return LineSpan(first: cl.byteAt(next.get.first, line),
                    last: cl.byteAt(next.get.last, line))
  let here = cl.byteAt(at, line)
  LineSpan(first: here, last: here)

# ===========================================================================
# CUTS — where a line can be split without changing its clusters
# ===========================================================================
#
# A line source is anything with `cutByte(src, i)` (the byte at `i`) and
# `cutSlice(src, a, b)` (bytes `a ..< b`); a line is `src[first ..< last]`.
# A string is one, below; the editing core reads a document's rope through
# the same two names, so a word motion on a one-megabyte line copies the
# window it reads and nothing else.

template cutByte*(s: string; i: int): char = s[i]
template cutSlice*(s: string; a, b: int): string = s[a ..< b]

const
  MaxClaim = 6
    ## The most bytes `std/unicode.fastRuneAt` consumes for one code point.
  WordWindowBytes* = 256
    ## How far either side of the caret a word motion first reads.
  CutSearchBytes* = 1024
    ## How far a cut is looked for before the line's own edge is used instead.

var wordWindowBytesRead* = 0
  ## The bytes word motions have read into windows and segmented, ever: what
  ## the suite bounds to show that a motion on a long line reads a window of
  ## it and not the line.

func claimOf(lead: char; avail: int): int {.inline.} =
  ## The bytes `fastRuneAt` — the decoder `graphemeClusters` uses — consumes at
  ## a byte `lead` with `avail` bytes left in the text. It does not check
  ## continuation bytes, so a malformed lead claims its length whenever the
  ## text is long enough, and one that is not claims one byte (U+FFFD).
  let b = uint8(lead)
  let n =
    if b <= 127'u8: 1
    elif b shr 5 == 0b110'u8: 2
    elif b shr 4 == 0b1110'u8: 3
    elif b shr 3 == 0b11110'u8: 4
    elif b shr 2 == 0b111110'u8: 5
    elif b shr 1 == 0b1111110'u8: 6
    else: 1
  if n <= avail: n else: 1

func codePointAt[S](src: S; last, i: int): int32 =
  ## The code point `fastRuneAt` decodes at `i` of a text ending at `last`.
  mixin cutByte
  let b0 = uint32(uint8(cutByte(src, i)))
  let n = claimOf(char(b0), last - i)
  if n == 1:
    if b0 >= 0xC0'u32 and b0 <= 0xFD'u32: return 0xFFFD'i32  # a truncated lead
    return int32(b0)
  let lead = [0'u32, 0'u32, 0x1F'u32, 0x0F'u32, 0x07'u32, 0x03'u32, 0x01'u32]
  var v = b0 and lead[n]
  for k in 1 ..< n:
    v = (v shl 6) or (uint32(uint8(cutByte(src, i + k))) and 0x3F'u32)
  int32(v)

func isDecoderPos[S](src: S; first, last, p: int): bool =
  ## Whether decoding from `first` lands on `p` whatever came before: every
  ## code point that could start in the six bytes before `p` ends at or
  ## before it. A code point starting further back is at most six bytes long.
  mixin cutByte
  if p <= first or p >= last: return true
  for y in max(first, p - (MaxClaim - 1)) ..< p:
    if y + claimOf(cutByte(src, y), last - y) > p: return false
  true

func certainBreak(a, b: int32): bool =
  ## Whether UAX #29 (`width.graphemeClusters`) breaks between code points `a`
  ## and `b` in EVERY context, and a scan that starts at `b` sees the clusters
  ## after it as one that started earlier does
  ## (https://www.unicode.org/reports/tr29/#Grapheme_Cluster_Boundary_Rules).
  ## The pair rules are decided exactly. The rules that look back past the
  ## pair answer "not certain" wherever they could join it: GB11 for a ZWJ
  ## before a pictograph, GB12/13 for two regional indicators, GB9c for a
  ## consonant after a linker or an extender. That costs a cut, never a
  ## cluster; and no rule at a later position can look back past `b`,
  ## because each of their look-behinds stops at a code point `b` cannot be.
  let ka = graphemeBreakKind(a)
  let kb = graphemeBreakKind(b)
  if ka == gbCR and kb == gbLF: return false                       # GB3
  if ka in {gbControl, gbCR, gbLF}: return true                    # GB4
  if kb in {gbControl, gbCR, gbLF}: return true                    # GB5
  if ka == gbL and kb in {gbL, gbV, gbLV, gbLVT}: return false     # GB6
  if ka in {gbLV, gbV} and kb in {gbV, gbT}: return false          # GB7
  if ka in {gbLVT, gbT} and kb == gbT: return false                # GB8
  if kb in {gbExtend, gbZWJ, gbSpacingMark}: return false          # GB9, 9a
  if ka == gbPrepend: return false                                 # GB9b
  if ka == gbZWJ and isExtendedPictographic(b): return false       # GB11
  if ka == gbRegionalIndicator and kb == gbRegionalIndicator:      # GB12/13
    return false
  if inCBKind(b) != incbNone and                                   # GB9c
     (inCBKind(b) != incbConsonant or inCBKind(a) in {incbLinker, incbExtend}):
    return false
  true

func isClusterCut*[S](src: S; first, last, p: int): bool =
  ## Whether the line `src[first ..< last]` can be cut at `p` without changing
  ## a cluster: `graphemeClusters` of the bytes before `p` and of the bytes
  ## after it are the line's own clusters on either side. The line's edges are
  ## cuts; a byte inside a code point never is; between two code points it is
  ## `certainBreak`.
  mixin cutByte
  if p <= first or p >= last: return true
  if (ord(cutByte(src, p)) and 0xC0) == 0x80: return false
  if not isDecoderPos(src, first, last, p): return false
  # The code point before `p` starts at the last decoder position before it,
  # which is the nearest one that claims exactly up to `p`.
  var x = -1
  for z in countdown(p - 1, max(first, p - MaxClaim)):
    if z + claimOf(cutByte(src, z), last - z) == p and
       isDecoderPos(src, first, last, z):
      x = z
      break
  if x < 0: return false
  certainBreak(codePointAt(src, last, x), codePointAt(src, last, p))

func cutAtOrBefore*[S](src: S; first, last, p: int;
                       search = CutSearchBytes): int =
  ## The last cut at or before `p` within `search` bytes; `first` when there is
  ## none (the line's start is always one).
  var q = min(max(p, first), last)
  let stop = max(first, q - search)
  while q > stop:
    if isClusterCut(src, first, last, q): return q
    dec q
  first

func cutAtOrAfter*[S](src: S; first, last, p: int;
                      search = CutSearchBytes): int =
  ## The first cut at or after `p` within `search` bytes; `last` when there is
  ## none.
  var q = min(max(p, first), last)
  let stop = min(last, q + search)
  while q < stop:
    if isClusterCut(src, first, last, q): return q
    inc q
  last

# ===========================================================================
# THE WORD MOTIONS, OVER A WINDOW
# ===========================================================================

func startLeftIn(c: WordClassifier; w: string; byteCol: int;
                 openLeft, openRight: bool): int =
  ## `Ctrl+Left` in window `w`, or -1 when the answer depends on bytes beyond
  ## an open edge. The previous word's start is found where a scan stops at a
  ## different class, which is inside the window; a word that starts at the
  ## window's first cluster, behind an open left edge, may start further
  ## back, so the window cannot answer. Its end may run off the
  ## right edge, but the length test only asks whether the word is ONE
  ## cluster, and with a cluster at or after the caret in the window (`at <
  ## cl.len`) a word that reaches the edge has at least two either way.
  let cl = c.clustersOf(w)
  let at = cl.clusterAtOrBefore(byteCol)
  if openRight and at >= cl.len: return -1
  var prev = cl.previousWord(at)
  if openLeft and (prev.isNone or prev.get.first == 0): return -1
  if prev.isSome and prev.get.kind == wkSeparator and
     prev.get.last - prev.get.first == 1 and prev.get.nextClass == wcRegular:
    prev = cl.previousWord(prev.get.first)
    if openLeft and (prev.isNone or prev.get.first == 0): return -1
  if prev.isSome: cl.byteAt(prev.get.first, w) else: 0

func endRightIn(c: WordClassifier; w: string; byteCol: int;
                openLeft, openRight: bool): int =
  ## `Ctrl+Right` in window `w`, or -1 when the answer depends on bytes beyond
  ## an open edge: the mirror of `startLeftIn`. The next word's start, which a
  ## scan back from its end may take past the window's left edge, matters only
  ## to the one-cluster test, and with a cluster before the caret in the
  ## window (`at > 0`) a word holding the caret has two either way.
  let cl = c.clustersOf(w)
  let at = cl.clusterAtOrBefore(byteCol)
  if openLeft and at == 0: return -1
  var next = cl.nextWord(at)
  if openRight and (next.isNone or next.get.last == cl.len): return -1
  if next.isSome and next.get.kind == wkSeparator and
     next.get.last - next.get.first == 1 and next.get.nextClass == wcRegular:
    next = cl.nextWord(next.get.last)
    if openRight and (next.isNone or next.get.last == cl.len): return -1
  if next.isSome: cl.byteAt(next.get.last, w) else: w.len

template windowed(c: WordClassifier; src: untyped; first, last, at, radius: int;
                  inWindow: untyped): int =
  ## Run `inWindow(c, window, at - a, openLeft, openRight)` over windows of
  ## the line around `at`, four times wider each time it cannot answer, and
  ## return its answer as a position of `src`. A window as wide as the line
  ## always answers.
  mixin cutSlice
  var r = max(1, radius)
  var answer = -1
  while true:
    let a = if at - r <= first: first
            else: cutAtOrBefore(src, first, last, at - r)
    let b = if at + r >= last: last
            else: cutAtOrAfter(src, first, last, at + r)
    {.cast(noSideEffect).}:
      wordWindowBytesRead += b - a
    let got = inWindow(c, cutSlice(src, a, b), at - a, a > first, b < last)
    if got >= 0:
      answer = a + got
      break
    r = if r > (last - first) div 2: last - first else: r * 4
  answer

func wordStartLeftOf*[S](c: WordClassifier; src: S; first, last, at: int;
                         radius = WordWindowBytes): int =
  ## Where `Ctrl+Left` lands on the line `src[first ..< last]` from caret
  ## boundary `at`: Monaco's `WordOperations.moveWordLeft` with
  ## `WordStartFast` (VS Code's `cursorWordLeft`) for one cursor — the start
  ## of the previous word, a single separator before a regular word skipped,
  ## so `foo.bar|` goes to `foo.|bar` and then to `|foo.bar`. `first` when
  ## there is no word before. The step onto the previous line is the
  ## caller's.
  ##
  ## The answer is a position of `src`, read from a window around `at` (see
  ## the module's header). `radius` is the first window's reach either side:
  ## the suite passes a few bytes to make every line long, and a radius as
  ## wide as the line reads the whole line in one window.
  mixin cutByte, cutSlice
  let at = min(max(at, first), last)
  windowed(c, src, first, last, at, radius, startLeftIn)

func wordEndRightOf*[S](c: WordClassifier; src: S; first, last, at: int;
                        radius = WordWindowBytes): int =
  ## Where `Ctrl+Right` lands on the line `src[first ..< last]` from caret
  ## boundary `at`: Monaco's `WordOperations.moveWordRight` with `WordEnd`
  ## (VS Code's `cursorWordEndRight`) — the end of the next word, a single
  ## separator before a regular word skipped, so `|foo.bar` goes to
  ## `foo|.bar` and then to `foo.bar|`. `last` when there is no word after.
  ## The step onto the next line is the caller's. Read from a window around
  ## `at`, as `wordStartLeftOf` is.
  mixin cutByte, cutSlice
  let at = min(max(at, first), last)
  windowed(c, src, first, last, at, radius, endRightIn)

