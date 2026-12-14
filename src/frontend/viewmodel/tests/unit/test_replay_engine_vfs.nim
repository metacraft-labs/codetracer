## Headless tests for the in-browser tracer's result → engine-VFS transform.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob. The subject is
## pure — no browser, no worker, no `when defined(js)` — so the backend the
## renderer ships on runs all of it.
##
## Compile and run:
##   nim c  -r src/frontend/viewmodel/tests/unit/test_replay_engine_vfs.nim
##   nim js -r src/frontend/viewmodel/tests/unit/test_replay_engine_vfs.nim
##
## ## What this suite is for
##
## Two false passes live on this path, and every case below exists to red on
## one of them:
##
##   1. A trace that LOADS AND REPORTS SUCCESS WHILE CARRYING ZERO STEPS. An
##      artifact compiled without debug instrumentation traces to one event and
##      no steps; both wasm modules answer `ok` over it, the engine accepts the
##      container, and the session opens onto an empty timeline. So the
##      counts are asserted as counts, and a step-less document is a defect
##      before anything is posted to a worker.
##   2. A session that RESOLVES POSITIONS THAT ARE ALL `missingPath`. In a
##      browser every recorded path is that case unless the trace's own source
##      text is written into the VFS under the recorded key — so a payload that
##      carries no source view is a defect too, and the key each view is filed
##      under is asserted against `paths[path_id]` rather than against the
##      view's own name.
##
## The fixture is the real `TraceResult` shape `noir_tracer_wasm` answers
## (`codetracer-specs/Recording-Backends/Browser-Recording-Container.md` §5),
## byte-array `content` included, because `SourceView.content` is a `Vec<u8>`
## under plain serde and decoding it as a string yields empty source for every
## file while looking like it worked. The container bytes are opaque to this
## module beyond their CTFS magic, so the fixture carries a magic-prefixed
## stand-in rather than a recording.

import std/[base64, json, strutils, unittest]
import ../../../../common/assertion_tally

import ../../platform/replay_engine_vfs

# ---------------------------------------------------------------------------
# Counted assertions. `counted` is a TEMPLATE so `check` is inlined into the
# `test` body where `testStatusIMPL` is in scope — inside a proc every check
# would print and still report [OK]. Same reasoning as
# `test_noir_wasm_delivery.nim`.
# ---------------------------------------------------------------------------
var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 110
  ## Asserted after the last test (`whenEveryTestRan`). Update it deliberately, in the same commit as
  ## the checks that moved it.

# ---------------------------------------------------------------------------
# Fixtures — the shape `noir-tracer` actually answers.
# ---------------------------------------------------------------------------

const
  MainPath = "/virtual/a_1_mul/src/main.nr"
  RelativePath = "hello_noir/src/main.nr"
  MainSource = "fn main(x: Field, y: pub Field) {\n    assert(x * y == 6);\n}\n"

proc byteArray(text: string): JsonNode =
  result = newJArray()
  for ch in text: result.add newJInt(ord(ch))

const CtfsMagic = "\xC0\xDE\x72\xAC\xE2"
  ## The first five bytes of every CTFS container; the engine's VFS loader
  ## keys on them.

proc containerBytes(): string = CtfsMagic & "\x00\x01 a container body"

proc memoryTrace(steps = 2; withSourceView = true; paths = @[MainPath];
                 workdir = ""; container = containerBytes()): string =
  var pathArray = newJArray()
  for path in paths: pathArray.add newJString(path)
  var views = newJArray()
  if withSourceView:
    views.add %*{
      "path_id": 0, "view_kind": 0, "view_name": paths[0],
      "content": byteArray(MainSource), "sourcemap": newJArray()}
  $(%*{
    "container": encode(container), "paths": pathArray,
    "source_views": views, "workdir": workdir, "capabilities": %*{},
    "steps": steps, "calls": 1})

proc fileNamed(payload: ReplayVfsPayload; path: string): string =
  for file in payload.files:
    if file.path == path: return file.content
  ""

proc hasFile(payload: ReplayVfsPayload; path: string): bool =
  for file in payload.files:
    if file.path == path: return true
  false

suite "a browser-produced MemoryTrace becomes the files the engine reads":

  test "the trace lands as the one container setup_from_vfs opens":
    let payload = replayVfsPayload(memoryTrace())
    counted payload.defects.len == 0
    counted payload.traceFolder == "trace"
    counted payload.hasFile("trace/trace.ct")
    # The container is passed through byte for byte: it is the recording.
    counted payload.fileNamed("trace/trace.ct") == containerBytes()
    # And nothing of the retired JSON layout is written.
    counted not payload.hasFile("trace/trace.json")
    counted not payload.hasFile("trace/trace_metadata.json")

  test "a result whose container is not a CTFS container is refused":
    for bad in ["", "not a container", "\xC0\xDE"]:
      let payload = replayVfsPayload(memoryTrace(container = bad))
      counted payload.defects.len > 0
      counted payload.files.len == 0

  test "the retired event-list document is refused by name":
    # What a tracer older than the `.ct` result answered. Reading it would
    # mean handing the engine a `trace.json`, which it no longer opens.
    let legacy = $(%*{"events": [], "paths": [MainPath], "source_views": []})
    let payload = replayVfsPayload(legacy)
    counted payload.defects.len == 1
    counted "no `.ct` container" in payload.defects[0]
    counted payload.files.len == 0

  test "the counts are counted, so a step-less trace cannot report success":
    # Arm 1 of the acceptance: the false pass is a trace that loads and reports
    # success while carrying zero steps.
    let good = replayVfsPayload(memoryTrace(steps = 7))
    counted good.steps == 7
    counted good.calls == 1
    counted good.defects.len == 0

    let stepless = replayVfsPayload(memoryTrace(steps = 0))
    counted stepless.steps == 0
    counted stepless.defects.len == 1
    counted "no steps" in stepless.defects[0]
    # Nothing is posted to a worker for a defective payload — a caller that
    # ignored `defects` would otherwise still get a launchable trace.
    counted stepless.files.len == 0

  test "an empty document is refused by name rather than by exception":
    for raw in ["", "not json at all", "[1,2,3]", "{}"]:
      let payload = replayVfsPayload(raw)
      counted payload.defects.len > 0
      counted payload.files.len == 0

  test "the source text is filed under the recorded path, verbatim":
    # Arm 2: without this the session resolves positions that are all
    # `missingPath`, which reads as success and displays nothing.
    let payload = replayVfsPayload(memoryTrace())
    counted payload.sourceViews == 1
    counted payload.sourceFileCount == 1
    counted payload.hasFile(MainPath)
    counted payload.fileNamed(MainPath) == MainSource
    # The key is `paths[path_id]` and NOT the view's own `view_name`, and not
    # a path under the trace folder: the engine probes the recorded string.
    counted not payload.hasFile("trace/" & MainPath)

  test "a byte-array content is decoded as bytes, not read as a string":
    # `SourceView.content` is a `Vec<u8>`. Under plain serde that is a JSON
    # array of integers; a reader that expected a string would produce empty
    # source for every file and every position would go dark with no error.
    let payload = replayVfsPayload(memoryTrace())
    let text = payload.fileNamed(MainPath)
    counted text.len == MainSource.len
    counted text.startsWith("fn main")
    counted text.endsWith("}\n")

  test "a trace that embeds no source is a defect, not a quiet degradation":
    let payload = replayVfsPayload(memoryTrace(withSourceView = false))
    counted payload.sourceViews == 0
    counted payload.defects.len == 1
    counted "no source text" in payload.defects[0]
    counted payload.files.len == 0

  test "a relative recorded path is written under BOTH spellings":
    # THIS CASE USED TO ASSERT A REFUSAL, and the refusal was wrong. The
    # reasoning behind it was right — the engine's flat key store is probed
    # bare by `find_real_path` and workdir-joined by `StepLinesLoader`, so one
    # key would satisfy one probe — but the conclusion was measured against
    # the engine and never against the product. The browser Noir compiler is
    # handed a virtual package tree and records `hello_noir/src/main.nr`.
    # Every trace a tab can produce is the refused case, so this module would
    # have rejected all of them and shown the user a defect naming the
    # engine's probe order.
    let payload = replayVfsPayload(memoryTrace(paths = @[RelativePath],
                                               workdir = "trace"))
    counted payload.defects.len == 0
    counted payload.sourceViews == 1
    # Both keys carry the same bytes, so whichever probe asks, it hits.
    counted payload.hasFile(RelativePath)
    counted payload.hasFile("trace/" & RelativePath)
    counted payload.fileNamed(RelativePath) == MainSource
    counted payload.fileNamed("trace/" & RelativePath) == MainSource

  test "a container with no workdir gets the key the engine probes":
    # The in-browser tracer's `.ct` records an empty workdir. Measured in a
    # browser: the engine then reports `./hello_noir/src/main.nr` in every
    # `ct/complete-move`, and with only the bare key written every position
    # came back `missingPath` and the editor painted nothing.
    let payload = replayVfsPayload(memoryTrace(paths = @[RelativePath],
                                               workdir = ""))
    counted payload.defects.len == 0
    counted payload.hasFile(RelativePath)
    counted payload.hasFile("./" & RelativePath)
    counted payload.fileNamed("./" & RelativePath) == MainSource

  test "an absolute recorded path still writes exactly one key":
    # `PathBuf::join` discards the base for an absolute path, so all three
    # probes collapse onto one string and a second entry would be dead weight
    # in a map that holds a whole recording's source.
    counted vfsKeysFor(MainPath, "/anything").len == 1
    counted vfsKeysFor(MainPath, "/anything") == @[MainPath]
    counted vfsKeysFor(RelativePath, "trace") ==
      @[RelativePath, "trace/" & RelativePath]
    counted vfsKeysFor("", "trace").len == 0
    # An EMPTY workdir is not "no join": both CTFS readers open such a
    # container with `.` as the workdir, so `StepLinesLoader` probes
    # `./hello_noir/src/main.nr`. The in-browser tracer's container records no
    # workdir, so this is the key every browser trace needs.
    counted vfsKeysFor(RelativePath, "") ==
      @[RelativePath, "./" & RelativePath]
    counted vfsKeysFor(MainPath, "") == @[MainPath]

  test "a location is retargeted to the spelling the renderer opens tabs by":
    # The compiler records `hello_noir/src/main.nr`; the renderer keys tabs by
    # `/hello_noir/src/main.nr`. A location handed to `editor_service` in the
    # compiler's spelling opens a SECOND, empty tab beside the one the user is
    # looking at, which is the failure that looks like it worked.
    counted rendererSpelling(RelativePath, "hello_noir", "/hello_noir") ==
      "/hello_noir/src/main.nr"
    # A path outside the package is passed through rather than having a slash
    # bolted on: inventing a project-relative identity for a stdlib source
    # would make a location claim the project contains a file it does not.
    counted rendererSpelling("std/option.nr", "hello_noir", "/hello_noir") ==
      "std/option.nr"
    counted rendererSpelling("", "hello_noir", "/hello_noir") == ""
    counted rendererSpelling(RelativePath, "", "/hello_noir") == RelativePath

    # The walk covers every `location` in a frame, not one known key: the
    # engine puts a `Location` in `ct/complete-move`'s body AND in a call, and
    # a rewrite that knew only the first would leave the calltrace pointing at
    # the compiler's spelling.
    var frame = %*{
      "event": "ct/complete-move",
      "body": {
        "location": {"path": RelativePath, "line": 3},
        "calls": [{"location": {"path": RelativePath, "line": 1}}]}}
    let rewritten = retargetLocationPaths(frame, "hello_noir", "/hello_noir")
    # A COUNT, because zero over a frame that carries a location is the silent
    # case — the session steps, the position resolves, and a second empty tab
    # opens.
    counted rewritten == 2
    counted frame["body"]["location"]["path"].getStr == "/hello_noir/src/main.nr"
    counted frame["body"]["calls"][0]["location"]["path"].getStr ==
      "/hello_noir/src/main.nr"
    # Idempotent: a frame that has already been retargeted is left alone, so a
    # host that installed the translation twice does not double-prefix.
    counted retargetLocationPaths(frame, "hello_noir", "/hello_noir") == 0

    # THE WORKDIR JOIN THE ENGINE APPLIES, undone. Measured in a browser: a
    # relative recording gets the trace folder as its workdir, so the engine
    # reports `trace/hello_noir/src/main.nr` — consistent on its side, and a
    # path the renderer cannot open on ours.
    counted stripTraceFolder("trace/hello_noir/src/main.nr", "trace") ==
      "hello_noir/src/main.nr"
    counted stripTraceFolder("hello_noir/src/main.nr", "trace") ==
      "hello_noir/src/main.nr"
    counted stripTraceFolder("/abs/main.nr", "trace") == "/abs/main.nr"
    counted stripTraceFolder("tracey/main.nr", "trace") == "tracey/main.nr"
    counted stripTraceFolder("trace/x.nr", "") == "trace/x.nr"
    # The `.` an empty workdir is joined as comes off the same way.
    counted stripTraceFolder("./hello_noir/src/main.nr", "trace") ==
      "hello_noir/src/main.nr"
    counted stripTraceFolder("./hello_noir/src/main.nr", "") ==
      "hello_noir/src/main.nr"
    var dotJoined = %*{"body": {"location": {"path": "./" & RelativePath}}}
    counted retargetLocationPaths(dotJoined, "hello_noir", "/hello_noir") == 1
    counted dotJoined["body"]["location"]["path"].getStr ==
      "/hello_noir/src/main.nr"
    var joined = %*{"body": {"location": {"path": "trace/" & RelativePath}}}
    counted retargetLocationPaths(joined, "hello_noir", "/hello_noir") == 1
    counted joined["body"]["location"]["path"].getStr ==
      "/hello_noir/src/main.nr"

    # ALL THREE PATH KEYS. `editor_service` keys its `tab-load` round trip on
    # `highLevelPath`, so a rewrite that reached only `path` produced a
    # session that resolved its position, held the source, and painted
    # nothing — correct everywhere a test looked, blank where a user looked.
    var full = %*{"body": {"location": {
      "path": "trace/" & RelativePath,
      "highLevelPath": "trace/" & RelativePath,
      "lowLevelPath": "trace/" & RelativePath,
      "functionName": "main"}}}
    counted retargetLocationPaths(full, "hello_noir", "/hello_noir") == 3
    for key in ["path", "highLevelPath", "lowLevelPath"]:
      counted full["body"]["location"][key].getStr == "/hello_noir/src/main.nr"
    # A key that merely CONTAINS a path-like string is left alone, so the
    # walk cannot start rewriting function names or messages.
    counted full["body"]["location"]["functionName"].getStr == "main"

    # THE RULE, NOT THE LIST. A fourth path field read by a fourth consumer is
    # how the three-key version regressed into a one-key version; the suffix
    # rule means a `Location` that grows one is covered on the day it appears
    # rather than on the day a user reports a blank editor.
    counted isLocationPathKey("path")
    counted isLocationPathKey("highLevelPath")
    counted isLocationPathKey("lowLevelPath")
    counted isLocationPathKey("expansionPath")
    counted not isLocationPathKey("functionName")
    counted not isLocationPathKey("pathId")
    var future = %*{"location": {
      "path": "trace/" & RelativePath, "somethingNewPath": "trace/" & RelativePath}}
    counted retargetLocationPaths(future, "hello_noir", "/hello_noir") == 2
    counted future["location"]["somethingNewPath"].getStr ==
      "/hello_noir/src/main.nr"

  test "vfsJoin is the engine's join, not the host's":
    # `os./` emits a backslash on a Windows build of this lane and the VFS key
    # is compared byte-for-byte against a `/`-joined probe.
    counted vfsJoin("trace", "trace.ct") == "trace/trace.ct"
    counted vfsJoin("trace/", "trace.ct") == "trace/trace.ct"
    counted vfsJoin("", "trace.ct") == "trace.ct"

  test "a caller may name the folder the engine launches against":
    let payload = replayVfsPayload(memoryTrace(), traceFolder = "session-4")
    counted payload.defects.len == 0
    counted payload.hasFile("session-4/trace.ct")
    counted not payload.hasFile("trace/trace.ct")
    # The source view is NOT under the folder — its key is the recorded path.
    counted payload.hasFile(MainPath)
    counted payload.sourceFileCount == 1

  test "this module imports no `std/os`, and that is a shipped-target rule":
    ## THE GUARD FOR THE DEFECT THIS SUITE COULD NOT CATCH.
    ##
    ## `os.isAbsolute` has branches for posix, for dos-like filesystems and
    ## for `defined(nodejs)`, and an `else` that is `raiseAssert "unreachable"`.
    ## A browser `nim js` build matches none of the three. This lane runs
    ## `nim js -d:nodejs`, so every case above took the node branch and passed
    ## while a deployed tab raised an `AssertionDefect` on the first call —
    ## measured, with the trace already produced and the host already asked.
    ##
    ## No behavioural assertion could have found that, because the lane and
    ## the shipped target differ in the define that selects the branch. So the
    ## assertion is on the SOURCE: this module is compiled into a browser
    ## bundle, and `std/os` is a module whose browser behaviour is
    ## `raiseAssert`. Reasoning about which of its procs happen to be safe is
    ## how this comes back.
    const Source = staticRead("../../platform/replay_engine_vfs.nim")
    # Walked through a `let`, never the `const`: an inline iterator over a
    # `const` rebuilds the whole literal at every character access on the JS
    # backend (`ci/test/js-const-iteration-test.sh` says why and refuses it).
    let source = Source
    var importsOs = false
    for line in source.splitLines:
      let trimmed = line.strip
      if not trimmed.startsWith("import ") and not trimmed.startsWith("from "):
        continue
      # `std/[json, strutils]` and `std/os` and `os` all have to be caught,
      # and a mention inside a doc comment must not be.
      if trimmed.contains("std/os") or trimmed.contains(" os,") or
         trimmed.endsWith(" os") or trimmed.contains("[os,") or
         trimmed.contains(", os]") or trimmed.contains(", os,"):
        importsOs = true
    counted not importsOs

  test "the recorded-path predicates do not consult the host":
    # `/`-rooted whatever the machine, because these strings came from a
    # virtual filesystem and not from a disk.
    counted isRecordedAbsolute("/virtual/a/src/main.nr")
    counted not isRecordedAbsolute("hello_noir/src/main.nr")
    counted not isRecordedAbsolute("")
    counted not isRecordedAbsolute(".")
    # A desktop-made recording opened in a browser keeps its identity rather
    # than being silently reclassified as relative.
    counted isRecordedAbsolute("C:/Users/x/src/main.nr")
    counted isRecordedAbsolute("C:\\Users\\x\\main.nr")
    counted not isRecordedAbsolute("C:main.nr")
    counted recordedParentDir("hello_noir/src/main.nr") == "hello_noir/src"
    counted recordedParentDir("/virtual/a/main.nr") == "/virtual/a"
    counted recordedParentDir("main.nr") == ""
    counted recordedParentDir("/main.nr") == ""

  whenEveryTestRan "the assertion count is measured":
    ## Every case above runs its checks through `counted`, so this number
    ## moving without a deliberate edit means a case stopped asserting.
    check countedAssertions == ExpectedAssertions
