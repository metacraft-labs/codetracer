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
##
## A tick held as an `int` is not whole on the WebAssembly backend either:
## there a Nim `int` is 32 bits, in storage too, so 9,276,738,568 came out
## truncated and the WASM ViewModel lanes failed what the JS fix (13369318b)
## made pass (codetracer-pm issue `2026-12-01-rr-ticks-past-2-31-are-not-read-
## whole-on-the-wasm-backend`). A tick is therefore a `Tick`: `int64` where an
## `int` may be narrower than a tick, and on the JS backend an `int` still,
## which is a JS number there (an `int64` would be a BigInt, which the ticks
## the desktop reads off the wire through `jsffi` are not).

import std/json

when defined(js):
  type Tick* = int
    ## A recording's tick: a JS number, whole up to 2^53.
else:
  type Tick* = int64
    ## A recording's tick: whole on every backend, the WebAssembly one's
    ## 32-bit `int` included.

{.push rangeChecks: off.}
proc wholeInt*(value: BiggestInt): int =
  ## `value` as an `int`, whole: unchecked, because on the JS backend the
  ## check is to 32 bits and the storage is not.
  int(value)
{.pop.}

proc wholeTick*(value: BiggestInt): Tick =
  ## `value` as a `Tick`, whole on every backend.
  when defined(js): wholeInt(value)
  else: Tick(value)

proc jsonWholeInt*(node: JsonNode; fallback: Tick = 0): Tick =
  ## An integer field as a `Tick`, whole; `fallback` when it is absent or not
  ## an integer.
  if node.isNil or node.kind != JInt: fallback
  else: wholeTick(node.getBiggestInt)
