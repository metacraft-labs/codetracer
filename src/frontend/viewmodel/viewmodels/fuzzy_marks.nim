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

import std/algorithm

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
