## json_ints.nim
##
## Reading a recording's large integers out of JSON whole, on every backend.
##
## An rr recording's ticks pass 2^31 in a long run (9,276,738,568 at the end
## of the Pascal sudoku solver's `main`). On the JS backend a Nim `int` is
## range-checked to 32 bits but stored as a JS number, which holds such a tick
## exactly, as every tick the desktop reads off the wire through `jsffi`
## already is. `JsonNode.getInt` and `int(node.getBiggestInt)` range-check, so
## they raised `RangeDefect` on the first such tick, and whatever was being
## read (a flow window, a step list, a value origin chain) was dropped.
##
## A field that is `int64`/`uint64` reads `getBiggestInt` directly; a field
## that is an `int` reads through `wholeInt`.

import std/json

{.push rangeChecks: off.}
proc wholeInt*(value: BiggestInt): int =
  ## `value` as an `int`, whole: unchecked, because on the JS backend the
  ## check is to 32 bits and the storage is not.
  int(value)
{.pop.}

proc jsonWholeInt*(node: JsonNode; fallback: int = 0): int =
  ## An integer field as an `int`, whole; `fallback` when it is absent or not
  ## an integer.
  if node.isNil or node.kind != JInt: fallback
  else: wholeInt(node.getBiggestInt)
