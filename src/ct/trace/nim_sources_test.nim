## The Nim sources a native recording of a Nim program carries
## (`nim_sources.bundleNimSources`): every file the generated C's source maps
## name is copied into the recording's `files/` payload, at its absolute path
## with the root stripped, and the rr recorder's `trace_paths.json` lists it.
##
## No mocks: a real folder laid out as `ct record` leaves one (a `nimcache/`
## with `.c.map` files in the compiler's Source Map v3 form, as
## `--sourcemap:on` writes them), real source files, and the files the
## procedure writes, read back.

import std/[json, os, strutils, unittest]
import ./nim_sources

proc scratch(name: string): string =
  result = getTempDir() / ("ct-nim-sources-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "the Nim sources a native recording carries":
  test "every file a source map names is copied into files/ and listed":
    let root = scratch("bundle")
    defer: removeDir(root)
    let project = root / "project"
    createDir(project)
    writeFile(project / "main.nim", "echo 1\n")
    writeFile(project / "helper.nim", "proc h*() = discard\n")
    let trace = root / "trace"
    createDir(trace / "nimcache")
    writeFile(trace / "nimcache" / "@mmain.nim.c", "/* generated */\n")
    writeFile(trace / "nimcache" / "@mmain.nim.c.map", $(%*{
      "version": 3, "file": "@mmain.nim.c",
      "sources": [project / "main.nim", project / "helper.nim",
                  root / "absent" / "gone.nim"],
      "mappings": ""}))
    writeFile(trace / "nimcache" / "@mhelper.nim.c.map", $(%*{
      "version": 3, "file": "@mhelper.nim.c",
      "sources": [project / "helper.nim"], "mappings": ""}))
    writeFile(trace / "trace_paths.json", $(%*[trace / "nimcache" / "@mmain.nim.c"]))

    let copied = bundleNimSources(trace)
    check copied.len == 2
    check (project / "main.nim") in copied
    check (project / "helper.nim") in copied
    # the payload layout the recorders write and the source provider reads
    let payload = payloadPathOf(trace, project / "main.nim")
    check payload.startsWith(trace / "files" / "")
    check payload.endsWith(project / "main.nim")
    check readFile(payload) == "echo 1\n"
    check readFile(payloadPathOf(trace, project / "helper.nim")) ==
      "proc h*() = discard\n"
    # a source not on this machine is skipped, not invented
    check not fileExists(payloadPathOf(trace, root / "absent" / "gone.nim"))

    addToTracePaths(trace, copied)
    let paths = parseJson(readFile(trace / "trace_paths.json"))
    var listed: seq[string]
    for p in paths: listed.add p.getStr
    # The maps are read in name order: @mhelper's lists helper.nim, then
    # @mmain's adds main.nim (its helper.nim is already listed).
    check listed == @[trace / "nimcache" / "@mmain.nim.c",
                      project / "helper.nim", project / "main.nim"]

  test "the sources come in the maps' name order, whatever the directory's order":
    # Sixteen maps, written in REVERSE name order, each naming one source of
    # its own. A reader that keeps the directory's order gets name order only
    # where the file system lists entries sorted: not creation order (that is
    # reversed here), not a hash order (one ordering of sixteen in 16!).
    let root = scratch("order")
    defer: removeDir(root)
    createDir(root / "nimcache")
    var expected: seq[string]
    for i in 0 ..< 16:
      expected.add root / ("m" & $char(ord('a') + i) & ".nim")
    for i in countdown(15, 0):
      let name = "@m" & $char(ord('a') + i) & ".nim.c.map"
      writeFile(root / "nimcache" / name,
                $(%*{"version": 3, "sources": [expected[i]], "mappings": ""}))
    check nimSourceMapSources(root / "nimcache") == expected

  test "a recording with no nimcache carries nothing more":
    let root = scratch("empty")
    defer: removeDir(root)
    check bundleNimSources(root).len == 0
    check not dirExists(root / "files")

  test "a copy already in the payload is kept, and listing twice adds nothing":
    let root = scratch("again")
    defer: removeDir(root)
    writeFile(root / "main.nim", "new\n")
    createDir(root / "nimcache")
    writeFile(root / "nimcache" / "@mmain.nim.c.map",
              $(%*{"version": 3, "sources": [root / "main.nim"], "mappings": ""}))
    let target = payloadPathOf(root, root / "main.nim")
    createDir(target.parentDir)
    writeFile(target, "recorded\n")
    writeFile(root / "trace_paths.json", "[]")
    let copied = bundleNimSources(root)
    check copied == @[root / "main.nim"]
    check readFile(target) == "recorded\n"
    addToTracePaths(root, copied)
    addToTracePaths(root, copied)
    check parseJson(readFile(root / "trace_paths.json")).len == 1
    check fileExists(root / "paths.json")
    check parseJson(readFile(root / "paths.json")).len == 1

  test "Bug #3: addToTracePaths creates M-REC-1.5 paths.json for local MCR traces without trace_paths.json":
    let root = scratch("mcr-paths")
    defer: removeDir(root)
    let proj = root / "netpulse"
    createDir(proj / "src")
    writeFile(proj / "src" / "codec_runtime.nim", "proc zigzagDecode*() = discard\n")
    let trace = root / "trace"
    createDir(trace / "nimcache")
    writeFile(trace / "nimcache" / "@pcodec_runtime.nim.c.map", $(%*{
      "version": 3, "file": "@pcodec_runtime.nim.c",
      "sources": [proj / "src" / "codec_runtime.nim"],
      "mappings": ""}))
    let copied = bundleNimSources(trace)
    addToTracePaths(trace, copied)
    check fileExists(trace / "paths.json")
    check not fileExists(trace / "trace_paths.json")
    let listed = parseJson(readFile(trace / "paths.json"))
    check listed.len == 1
    check listed[0].getStr == proj / "src" / "codec_runtime.nim"
