## src/frontend/tui/tests/test_read_inside_trace.nim
##
## The TUI's Generated C window reads a file from disk only when it is a file
## inside the recording's folder with every link on its way resolved
## (`host/trace_reads.readInsideTrace`); anything else gets the source
## provider's answer.

import std/[os, unittest]
import ../host/trace_reads

const Fallback = (ok: false, text: "", message: "from the provider")

proc scratch(tag: string): string =
  result = getTempDir() / ("ct_read_inside_trace_" & tag & "_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "the Generated C window reads only inside the recording's folder":
  test "a file inside is read":
    let root = scratch("inside")
    defer: removeDir(root)
    createDir(root / "trace" / "nimcache")
    writeFile(root / "trace" / "nimcache" / "main.c", "int main;")
    let got = readInsideTrace(root / "trace", root / "trace" / "nimcache" / "main.c", Fallback)
    check got.ok
    check got.text == "int main;"

  test "a link inside the folder that points out of it is not followed":
    let root = scratch("link")
    defer: removeDir(root)
    createDir(root / "trace" / "nimcache")
    writeFile(root / "outside.c", "outside")
    createSymlink(root / "outside.c", root / "trace" / "nimcache" / "main.c")
    let got = readInsideTrace(root / "trace", root / "trace" / "nimcache" / "main.c", Fallback)
    check not got.ok
    check got.message == "from the provider"

  test "a linked folder inside that leads out is not followed":
    let root = scratch("dirlink")
    defer: removeDir(root)
    createDir(root / "trace")
    createDir(root / "elsewhere")
    writeFile(root / "elsewhere" / "main.c", "elsewhere")
    createSymlink(root / "elsewhere", root / "trace" / "nimcache")
    let got = readInsideTrace(root / "trace", root / "trace" / "nimcache" / "main.c", Fallback)
    check not got.ok

  test "a path that climbs out with .. is not read":
    let root = scratch("dots")
    defer: removeDir(root)
    createDir(root / "trace")
    writeFile(root / "outside.c", "outside")
    let got = readInsideTrace(root / "trace", root / "trace" / ".." / "outside.c", Fallback)
    check not got.ok

  test "a missing file gets the provider's answer":
    let root = scratch("missing")
    defer: removeDir(root)
    createDir(root / "trace")
    let got = readInsideTrace(root / "trace", root / "trace" / "none.c", Fallback)
    check not got.ok
