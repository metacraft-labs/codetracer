## test_replay_engine_vfs_contract.nim
##
## The in-browser trace → engine-VFS transform's promises at their edges,
## pinned one at a time: the parts of `replay_engine_vfs.nim` that
## `test_replay_engine_vfs` only reaches with the documents and folder names
## the product happens to use.
##
##   - `replayVfsPayload` never raises. A `TraceResult` that leaves out its
##     `calls` count still loads, counting zero calls; one that leaves out
##     `steps` is refused by the step-less defect a user can read, not by an
##     exception out of the JSON layer.
##   - A trace folder or a package directory is a prefix whatever its length:
##     a one-character name is stripped or translated like any other.
##   - An EMPTY trace folder or package directory is no prefix at all. An
##     absolute recorded path (a desktop-made recording opened in a browser)
##     keeps its leading slash and is not re-rooted inside the project.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node). The subject is a pure
## transform, so every assertion is backend-independent.
##
## Compile and run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_replay_engine_vfs_contract.nim
##   nim js -d:nodejs -r src/frontend/viewmodel/tests/unit/test_replay_engine_vfs_contract.nim

import std/[base64, json, strutils, unittest]

import ../../platform/replay_engine_vfs

const
  MainPath = "/virtual/app/src/main.nr"
    ## Absolute, so the engine's three probes collapse onto this one key and
    ## the payload writes exactly one source file.
  MainSource = "fn main(x: Field) {\n    assert(x == 3);\n}\n"
  ContainerBytes = ctfsMagic & "\x00\x01 a container body"
    ## A CTFS-magic-prefixed stand-in: the container is opaque to this module
    ## beyond its first five bytes.

proc byteArray(text: string): JsonNode =
  ## `SourceView.content` is a `Vec<u8>` under plain serde, so it travels as
  ## a JSON array of integers rather than as a string.
  result = newJArray()
  for ch in text: result.add newJInt(ord(ch))

proc traceDocument(steps = 4; calls = 2; withSteps = true;
                   withCalls = true): string =
  ## A `TraceResult` in the shape `noir-tracer` answers, with either count
  ## left out on request.
  var document = %*{
    "container": encode(ContainerBytes),
    "paths": [MainPath],
    "source_views": [{
      "path_id": 0, "view_kind": 0, "view_name": MainPath,
      "content": byteArray(MainSource), "sourcemap": newJArray()}],
    "workdir": "",
    "capabilities": newJObject()}
  if withSteps: document["steps"] = %steps
  if withCalls: document["calls"] = %calls
  $document

suite "a TraceResult with a count left out is read, never raised over":
  test "a document without a call count loads, counting zero calls":
    let payload = replayVfsPayload(traceDocument(steps = 4, withCalls = false))
    # Calls are not what makes a trace steppable, so their absence is a zero
    # and not a defect: the session launches.
    check payload.defects.len == 0
    check payload.steps == 4
    check payload.calls == 0
    check payload.sourceViews == 1
    # The container the engine opens, then the one source file under its
    # recorded path.
    check payload.files.len == 2
    check payload.files[0].path == "trace/trace.ct"
    check payload.files[0].content == ContainerBytes
    check payload.files[1].path == MainPath
    check payload.files[1].content == MainSource

  test "a document without a step count is refused as step-less, not by an exception":
    let payload = replayVfsPayload(traceDocument(calls = 2, withSteps = false))
    # No step count is zero steps: the false pass this path refuses, named in
    # words a user can act on.
    check payload.steps == 0
    check payload.calls == 2
    check payload.defects.len == 1
    check "no steps" in payload.defects[0]
    # A refused payload carries nothing a caller could launch anyway.
    check payload.files.len == 0

suite "a trace folder or package directory is a prefix whatever its length":
  test "a one-character trace folder is stripped like any other":
    check stripTraceFolder("t/hello_noir/src/main.nr", "t") ==
      "hello_noir/src/main.nr"
    # The folder AND its slash: a sibling whose name merely starts with the
    # same letter is not inside it.
    check stripTraceFolder("tests/main.nr", "t") == "tests/main.nr"

  test "a location reported under a one-character trace folder reaches the renderer's spelling":
    # A caller may name the folder the engine launches against; the engine
    # then reports a relative recording joined onto it.
    var frame = %*{"body": {"location": {
      "path": "t/hello_noir/src/main.nr", "line": 3}}}
    check retargetLocationPaths(frame, "hello_noir", "/hello_noir",
                                traceFolder = "t") == 1
    check frame["body"]["location"]["path"].getStr == "/hello_noir/src/main.nr"

  test "a one-character package directory is translated like any other":
    check rendererSpelling("p/src/main.nr", "p", "/p") == "/p/src/main.nr"
    # Only paths inside the package: `pkg/` merely starts with the same letter.
    check rendererSpelling("pkg/src/main.nr", "p", "/p") == "pkg/src/main.nr"

suite "an empty trace folder or package directory is no prefix at all":
  test "with no trace folder an absolute path keeps its leading slash":
    # A desktop-made recording names absolute paths. With no trace folder
    # there is no join to undo, and dropping the slash would turn the path
    # into a relative one that names a different file.
    check stripTraceFolder(MainPath, "") == MainPath

  test "with no package directory an absolute path is not re-rooted in the project":
    # No package directory means no prefix to translate, and a path that
    # does not match a prefix is passed through rather than given a
    # project-relative identity the project does not have.
    check rendererSpelling(MainPath, "", "/hello_noir") == MainPath

  test "a session with no trace folder leaves a desktop recording's locations alone":
    var frame = %*{"body": {"location": {
      "path": MainPath, "highLevelPath": MainPath, "line": 3}}}
    # Zero rewrites: neither the folder strip nor the package translation
    # applies to an absolute path outside the package.
    check retargetLocationPaths(frame, "hello_noir", "/hello_noir",
                                traceFolder = "") == 0
    check frame["body"]["location"]["path"].getStr == MainPath
    check frame["body"]["location"]["highLevelPath"].getStr == MainPath
