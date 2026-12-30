## brackets.nim — bracket matching over a document, for the `matching-bracket`
## motion and for the matching-bracket highlight every front end draws.
##
## The scan is a byte count, not a parse: strings and comments are not skipped.
## That is what the desktop's highlight has always done (Monaco's default
## matcher with `bracketPairColorization` off counts brackets in code tokens,
## and the desktop's grammars put brackets in code), and what Vim's `%` does
## without `matchit`.
##
## TWO QUESTIONS, ONE SCAN. The motion (`%`) looks for the first bracket at or
## after the caret on its line; the highlight takes the bracket AT the caret,
## else the one just BEFORE it (Monaco's rule). Both then walk to the partner
## with `matchForward` / `matchBackward`, so the two cannot disagree about which
## bracket closes which. Which characters pair is data (`BracketPairs`): the
## motion's set has `<` `>` (Vim's default `matchpairs` plus angle brackets);
## the highlight's is Monaco's three.
##
## Pure. C and JavaScript backends.

type
  BracketPairs* = object
    ## `opens[i]` pairs with `closes[i]`.
    opens*, closes*: string

  BracketPair* = object
    found*: bool
    a*, b*: int
      ## Document offsets of the opening and the closing bracket.

const
  CodeBracketPairs* = BracketPairs(opens: "([{", closes: ")]}")
    ## Monaco's default `brackets`: what the highlight matches.
  MotionBracketPairs* = BracketPairs(opens: "([{<", closes: ")]}>")
    ## What the `matching-bracket` motion jumps between.
  NoScanLimit* = high(int)

func isOpen*(p: BracketPairs; c: char): bool = p.opens.find(c) >= 0
func isClose*(p: BracketPairs; c: char): bool = p.closes.find(c) >= 0
func isBracket*(p: BracketPairs; c: char): bool = p.isOpen(c) or p.isClose(c)

func partnerOf*(p: BracketPairs; c: char): char =
  ## The other half of `c`'s pair, `'\0'` when `c` is in no pair.
  let i = p.opens.find(c)
  if i >= 0: return p.closes[i]
  let j = p.closes.find(c)
  if j >= 0: return p.opens[j]
  '\0'

func matchForward*(doc: string; start: int; open, close: char;
                   limit = NoScanLimit): int =
  ## The offset of the `close` matching the `open` at `start`, or -1. At most
  ## `limit` bytes past `start` are scanned.
  var depth = 0
  var i = start
  while i < doc.len and i - start <= limit:
    if doc[i] == open: inc depth
    elif doc[i] == close:
      dec depth
      if depth == 0: return i
    inc i
  -1

func matchBackward*(doc: string; start: int; open, close: char;
                    limit = NoScanLimit): int =
  ## The offset of the `open` matching the `close` at `start`, or -1. At most
  ## `limit` bytes before `start` are scanned.
  var depth = 0
  var i = start
  while i >= 0 and start - i <= limit:
    if doc[i] == close: inc depth
    elif doc[i] == open:
      dec depth
      if depth == 0: return i
    dec i
  -1

func pairFrom*(doc: string; at: int; pairs: BracketPairs;
               limit = NoScanLimit): BracketPair =
  ## The pair the bracket at `at` belongs to.
  if at < 0 or at >= doc.len or not pairs.isBracket(doc[at]):
    return BracketPair()
  let c = doc[at]
  let p = pairs.partnerOf(c)
  if pairs.isOpen(c):
    let j = matchForward(doc, at, c, p, limit)
    if j >= 0: BracketPair(found: true, a: at, b: j) else: BracketPair()
  else:
    let j = matchBackward(doc, at, p, c, limit)
    if j >= 0: BracketPair(found: true, a: j, b: at) else: BracketPair()

func bracketPairAt*(doc: string; offset: int; pairs = CodeBracketPairs;
                    limit = 200_000): BracketPair =
  ## The highlight's question: the bracket at `offset`, else the one just
  ## before it, and its partner. 200,000 bytes is the scan bound the desktop
  ## has always used.
  var at = -1
  if offset >= 0 and offset < doc.len and pairs.isBracket(doc[offset]):
    at = offset
  elif offset > 0 and offset - 1 < doc.len and pairs.isBracket(doc[offset - 1]):
    at = offset - 1
  if at < 0: return BracketPair()
  pairFrom(doc, at, pairs, limit)

func firstBracketOnLineFrom*(doc: string; offset: int;
                             pairs = MotionBracketPairs): int =
  ## The motion's question: the first bracket at or after `offset` before the
  ## end of its line, or -1.
  var i = max(0, offset)
  while i < doc.len and doc[i] != '\n':
    if pairs.isBracket(doc[i]): return i
    inc i
  -1

func enclosingBracketPair*(doc: string; offset: int; pairs = CodeBracketPairs;
                           limit = 200_000): BracketPair =
  ## The innermost pair of `pairs` whose brackets enclose `offset` (an
  ## opening bracket before it whose partner is at or after it). What
  ## Monaco's `matchBrackets: "always"` highlights when the caret is next to
  ## no bracket. At most `limit` bytes before `offset` are scanned.
  ##
  ## At most ONE forward scan per kind of bracket fails: an opener left
  ## unclosed means every earlier unbalanced opener of its kind is unclosed
  ## too (its partner would have to come after the one that is missing), so
  ## those are skipped. Several unclosed openers before the caret cost one
  ## scan, not one each.
  var depth = newSeq[int](pairs.opens.len)
  var unclosed = newSeq[bool](pairs.opens.len)
  var i = min(offset, doc.len) - 1
  while i >= 0 and offset - i <= limit:
    let c = doc[i]
    let o = pairs.opens.find(c)
    let k = pairs.closes.find(c)
    if k >= 0:
      inc depth[k]
    elif o >= 0:
      if depth[o] > 0:
        dec depth[o]
      elif not unclosed[o]:
        let j = matchForward(doc, i, c, pairs.closes[o], limit)
        if j >= offset: return BracketPair(found: true, a: i, b: j)
        if j < 0: unclosed[o] = true
        # Unclosed (j < 0) or closed before `offset` by a partner the
        # backward count did not see: not an enclosing pair; keep looking.
    dec i
  BracketPair()
