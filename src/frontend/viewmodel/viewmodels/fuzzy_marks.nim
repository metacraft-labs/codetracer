## viewmodels/fuzzy_marks.nim — a fuzzy match's characters, wrapped in tags.
##
## The desktop palette (`ui/command_interpreter`) shows each result with the
## characters the query matched in bold. `fuzzysort` reports those characters
## as `_indexes`, and for a query with SEVERAL words (`:Toggle Word Wrap`) it
## matches each word on its own and returns the indexes word by word: they are
## then neither ascending nor distinct. Walking them as if they were ascending
## sliced `target[last ..< idx]` with `idx < last`, which raised a RangeDefect
## on every keystroke after the first space — and left that row unhighlighted.
##
## Plain Nim over `std/*`, compiled on both backends.

import std/[algorithm, strutils]

proc markMatches*(target: string; indexes: openArray[int];
                  open = "<b>"; close = "</b>"): string =
  ## `target` with the character at each of `indexes` wrapped in `open` and
  ## `close`. The indexes may come in any order and repeat; one outside the
  ## target is ignored. No index: the target unchanged.
  var marks: seq[int] = @[]
  for i in indexes:
    if i >= 0 and i < target.len:
      marks.add i
  if marks.len == 0:
    return target
  marks.sort()
  result = newStringOfCap(target.len + marks.len * (open.len + close.len))
  var last = 0
  for i in marks:
    if i < last:
      continue # a repeat
    result.add target[last ..< i]
    result.add open
    result.add target[i]
    result.add close
    last = i + 1
  result.add target[last ..< target.len]

proc matchPositions*(target, query: string): seq[int] =
  ## The positions in `target` of the letters `query` matched, ascending, for
  ## drawing them (the palette's rows, D-112). Each word of the query is found
  ## on its own: as one run of letters where the target holds it whole (any
  ## capitals), else letter by letter in order. A letter the target lacks (a
  ## typo the search let through) marks nothing.
  ##
  ## Worked out here rather than read from `fuzzysort`: its positions sit on
  ## the JavaScript result, which the sort by score copies into Nim objects
  ## without them.
  proc lower(c: char): char =
    if c in {'A'..'Z'}: char(ord(c) + 32) else: c
  var low = newString(target.len)
  for i, c in target:
    low[i] = lower(c)
  var taken = newSeq[bool](target.len)
  for rawWord in query.splitWhitespace():
    var word = newString(rawWord.len)
    for i, c in rawWord:
      word[i] = lower(c)
    let at = low.find(word)
    if at >= 0:
      for i in at ..< at + word.len:
        taken[i] = true
      continue
    var from0 = 0
    for c in word:
      let i = low.find(c, from0)
      if i < 0:
        continue
      taken[i] = true
      from0 = i + 1
  for i, t in taken:
    if t:
      result.add i
