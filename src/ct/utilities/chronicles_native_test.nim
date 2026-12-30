## chronicles_native_test.nim — `import chronicles` compiles natively against
## the pinned libraries, and a record reaches standard output.
##
## chronicles, stew, faststreams and serialization are pinned one by one under
## `libs/`, so a module one of them drops breaks another. Nothing else in this
## repository imports chronicles, so without this suite nothing compiles it. A
## probe run of THIS executable (the `CT_CHRONICLES_PROBE` branch) writes the
## records; the case reads them back.

import std/[os, osproc, strutils, unittest]
import chronicles

if existsEnv("CT_CHRONICLES_PROBE"):
  info "recording imported", id = 42, path = "/tmp/x", complete = true
  error "recorder failed", status = 3
  quit(0)

proc withoutColors(line: string): string =
  ## `line` without the `ESC [ … m` sequences chronicles writes to a pipe too.
  var at = 0
  while at < line.len:
    if line[at] == '\e':
      while at < line.len and line[at] != 'm': inc at
    else:
      result.add line[at]
    inc at

suite "chronicles on the native target":
  test "a record's level, message and values are written":
    putEnv("CT_CHRONICLES_PROBE", "1")
    let (output, code) = execCmdEx(quoteShell(getAppFilename()))
    delEnv("CT_CHRONICLES_PROBE")
    check code == 0
    let lines = output.withoutColors().strip().splitLines()
    check lines.len == 2
    if lines.len == 2:
      for (line, wanted) in [
          (lines[0], @["INF", "recording imported", "id=42", "path=/tmp/x", "complete=true"]),
          (lines[1], @["ERR", "recorder failed", "status=3"])]:
        for part in wanted:
          checkpoint "looking for " & part & " in " & line
          check part in line
