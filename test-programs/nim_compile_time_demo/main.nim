# Nim code that runs while the compiler builds it, and code that runs after.
# `defineCounters` is a macro: a loop with its own variables that calls a
# compile-time helper and prints while it expands. The `static:` block prints
# too. `main` is the program's run time, for the generated C and machine code.
import std/macros

proc counterName(prefix: string; i: int): string {.compileTime.} =
  result = prefix & $i
  echo "naming ", result

macro defineCounters(prefix: static[string]; count: static[int]): untyped =
  result = newStmtList()
  var total = 0
  for i in 1 .. count:
    let name = counterName(prefix, i)
    total += i * 10
    result.add newLetStmt(ident(name), newLit(i * 10))
  echo "defined ", count, " counters, total ", total

static:
  var greeting = "compiling"
  greeting.add " the demo"
  echo greeting

defineCounters("counter", 3)

proc scale(value, factor: int): int =
  result = value * factor
  if result > 100:
    result = 100

proc report(sum: int) =
  echo "sum=", sum

proc main() =
  var sum = 0
  sum += scale(counter1, 2)
  sum += scale(counter2, 3)
  sum += scale(counter3, 4)
  report(sum)

main()
