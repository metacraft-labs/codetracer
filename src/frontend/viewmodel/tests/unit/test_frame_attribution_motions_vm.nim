## Step Over / Reverse Step Over never stop inside the call they step over.
##
## A recorder writes a call record and the steps that run inside it. The
## replay-server knows which frame a step belongs to only from that order: a
## step written before the call record is a CALLER step, one frame too
## shallow. A recorder that writes a callee's definition-line step before its
## call record therefore makes Step Over from the call site stop on the
## callee's `def` line, and Reverse Step Over from the line after the call
## stop there too, although both motions promise to stay at the same or a
## shallower depth. Ruby's recorder did exactly that.
##
## This suite records a three-deep call chain (`outer -> middle -> inner`,
## called twice from the top level; the Ruby program is the Ruby recorder's
## `test-programs/rb_frame_attribution/`, the JavaScript one is
## `test-programs/js_frame_attribution/` here) with the real Ruby and
## JavaScript recorders, replays each recording with the real `replay-server`, and
## drives every motion through `DebugControlsVM.invokeToolbarStep`, the path
## a toolbar click takes. Each landing is checked as `(line, function,
## depth)` against the `@m:<id>` markers in the program source, so the
## assertions name lines instead of hard-coding numbers:
##
## * Step Over from each call site lands on the caller's next line, and
##   Reverse Step Over from that line lands back on the call site;
## * Step Into from the same call site DOES enter the callee, on its
##   definition line, one frame deeper (the vacuity guard: the trace really
##   has the calls Step Over is skipping, three distinct callee frames deep);
## * Reverse Step Into from the line after a call enters that call at its
##   last step.
##
## The negative control replays a recording made by the Ruby recorder BEFORE
## its fix (`fixtures/frame_attribution/pre_fix_ruby/`), and the same probes
## must report Step Over and Reverse Step Over landing on the callee's `def`
## line. That fixture is checked in because the defect is gone from the
## recorder; it was recorded from `/tmp/frame_attribution/` so it carries no
## workstation path.
##
## Nothing is mocked: recorders, replay-server and the ViewModel stack are
## the real ones. A missing recorder or replay-server FAILS the suite with a
## message naming what to build; it is never a skip.

import std/[json, os, osproc, strutils, tables, unittest]

import ../../headless_session
import ../../viewmodels/debug_controls_vm
import ../../../../common/replay_server_path

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if dirExists(dir / "src" / "db-backend") and dirExists(dir / "src" / "frontend"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate the codetracer checkout from " & currentSourcePath())

proc requireReplayServer(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

proc requireTool(envVar, sibling, hint: string): string =
  ## The recorder named by `envVar`, or the built sibling checkout's copy.
  ## Raises naming both places searched: this suite has no meaning without
  ## the recorder, so a missing one is a failure, not a skip.
  let fromEnv = getEnv(envVar, "")
  if fromEnv.len > 0 and fileExists(fromEnv):
    return fromEnv
  let candidate = repoRoot() / ".." / sibling
  if fileExists(candidate):
    return candidate
  raise newException(IOError, "prerequisite missing: " & envVar & " is " &
    (if fromEnv.len == 0: "unset" else: "'" & fromEnv & "' (no such file)") &
    " and " & candidate & " does not exist. " & hint)

proc rubyRecorderRepo(): string =
  ## The Ruby recorder checkout: `CODETRACER_RUBY_RECORDER_PATH` names the
  ## REPOSITORY (not its launcher), else the sibling checkout. Usable only
  ## when its native extension is built, and the launcher is checked into
  ## git, so the probe looks for the files the gem's loader
  ## (`CodeTracer::Native.load_extension!`) accepts, not for the launcher.
  let fromEnv = getEnv("CODETRACER_RUBY_RECORDER_PATH", "")
  result = if fromEnv.len > 0: fromEnv
           else: repoRoot() / ".." / "codetracer-ruby-recorder"
  let release = result / "gems" / "codetracer-ruby-recorder" / "ext" /
    "native_tracer" / "target" / "release"
  var built = false
  for name in ["codetracer_ruby_recorder.so", "codetracer_ruby_recorder.bundle",
               "libcodetracer_ruby_recorder.so", "libcodetracer_ruby_recorder.bundle",
               "libcodetracer_ruby_recorder.dylib", "libcodetracer_ruby_recorder.dll"]:
    if fileExists(release / name):
      built = true
  if not built:
    raise newException(IOError, "prerequisite missing: the Ruby recorder at " &
      result & " has no built native extension in " & release &
      (if fromEnv.len == 0: " (CODETRACER_RUBY_RECORDER_PATH is unset)" else: "") &
      ". Build it with `cd " & result & " && just build-extension`.")

proc rubyRecorder(): string =
  rubyRecorderRepo() / "gems" / "codetracer-ruby-recorder" / "bin" / "codetracer-ruby-recorder"

proc rubyProgram(): string =
  ## Ruby test programs live in the Ruby recorder's own `test-programs/`.
  result = rubyRecorderRepo() / "test-programs" / "rb_frame_attribution" / "frame_attribution.rb"
  if not fileExists(result):
    raise newException(IOError, "prerequisite missing: " & result &
      " (the Ruby recorder checkout predates the program; update it)")

proc jsRecorder(): string =
  requireTool("CODETRACER_JS_RECORDER_PATH",
    "codetracer-js-recorder/packages/cli/dist/index.js",
    "Build it with `cd ../codetracer-js-recorder && just build`.")

# ---------------------------------------------------------------------------
# Programs, markers and recordings
# ---------------------------------------------------------------------------

type
  Probe = object
    ## One recorded program and the marker lines its assertions use.
    name: string
    source: string             ## the program as recorded
    recording: string          ## the directory handed to replay-server
    markers: Table[string, int]

proc readMarkers(source: string): Table[string, int] =
  ## `@m:<id>` -> 1-based line. Each id must appear exactly once.
  var lineNo = 0
  for line in lines(source):
    inc lineNo
    let at = line.find("@m:")
    if at < 0:
      continue
    var id = ""
    for c in line[at + 3 .. ^1]:
      if c in IdentChars: id.add c
      else: break
    doAssert id.len > 0, "empty marker on line " & $lineNo & " of " & source
    doAssert id notin result, "duplicate marker @m:" & id & " in " & source
    result[id] = lineNo

const RequiredMarkers = ["inner_def", "inner_body", "middle_def", "middle_call",
  "middle_after", "outer_def", "outer_call", "outer_after", "top_call",
  "top_after", "top_print"]

proc marker(p: Probe; id: string): int =
  doAssert id in p.markers, "marker @m:" & id & " missing from " & p.source
  p.markers[id]

proc scratchDir(name: string): string =
  result = getTempDir() / ("ct_frame_attribution_" & name & "_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc runRecorder(cmd: string; what: string) =
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, what & " failed (exit " & $code & "):\n" & output

proc recordRuby(): Probe =
  let source = rubyProgram()
  let outDir = scratchDir("ruby")
  runRecorder("ruby " & quoteShell(rubyRecorder()) & " --out-dir " &
    quoteShell(outDir) & " " & quoteShell(source), "the Ruby recorder")
  Probe(name: "ruby", source: source, recording: outDir, markers: readMarkers(source))

proc recordJs(): Probe =
  let source = repoRoot() / "test-programs" / "js_frame_attribution" / "frame_attribution.js"
  let outDir = scratchDir("js")
  runRecorder("node " & quoteShell(jsRecorder()) & " record " & quoteShell(source) &
    " --out-dir " & quoteShell(outDir), "the JS recorder")
  Probe(name: "js", source: source, recording: outDir, markers: readMarkers(source))

proc preFixRuby(): Probe =
  ## The pre-fix recording of the SAME Ruby program: markers come from the
  ## current source, which has the same line numbers.
  let source = rubyProgram()
  let recording = currentSourcePath().parentDir / "fixtures" / "frame_attribution" / "pre_fix_ruby"
  doAssert dirExists(recording), "negative-control fixture missing: " & recording
  Probe(name: "ruby (pre-fix recording)", source: source, recording: recording,
    markers: readMarkers(source))

# ---------------------------------------------------------------------------
# Motions through the ViewModel
# ---------------------------------------------------------------------------

type
  Landing = object
    line: int
    function: string
    depth: int

proc `$`(l: Landing): string =
  "line " & $l.line & " in " & l.function & " at depth " & $l.depth

proc landing(s: HeadlessDebugSession): Landing =
  let loc = s.lastCompleteMoveEvent{"body", "location"}
  doAssert not loc.isNil, "no ct/complete-move location recorded yet"
  Landing(line: loc{"line"}.getInt, function: loc{"functionName"}.getStr,
    depth: loc{"callstackDepth"}.getInt)

proc move(s: HeadlessDebugSession; actionId: string): Landing =
  ## Click one toolbar motion and wait for the engine to land.
  ##
  ## The native backend's `send` blocks until the engine answers, so a motion
  ## the engine performed has its `ct/complete-move` queued by the time
  ## `invokeToolbarStep` returns. One that was refused or dropped has none,
  ## and waiting for it would hang; that is raised by name instead.
  let vm = s.session.debugControlsVM
  doAssert not vm.isNil, "the session has no DebugControlsVM"
  vm.invokeToolbarStep(actionId)
  var moved = false
  for ev in s.backend.eventQueue:
    if ev.getOrDefault("event").getStr("") == "ct/complete-move":
      moved = true
  if not moved:
    raise newException(ValueError, actionId & " produced no ct/complete-move")
  s.consumeNextCompleteMove()
  s.landing()

proc openAt(p: Probe; replayServer, markerId: string): (HeadlessDebugSession, Landing) =
  ## Open the recording and Step Into, one step at a time, until the first
  ## step on `markerId`'s line. Step Into is the motion that visits every
  ## step, so it reaches the line in a recording of either frame order.
  let s = newHeadlessDebugSession(p.recording, replayServer)
  let target = p.marker(markerId)
  var at = Landing(line: s.getCurrentLine())
  var hops = 0
  while at.line != target:
    inc hops
    doAssert hops < 200, p.name & ": never reached @m:" & markerId & " (line " & $target & ")"
    at = s.move("step-in")
  (s, at)

# ---------------------------------------------------------------------------
# The probes: one predicate per claim, shared by the checks and the control
# ---------------------------------------------------------------------------

type
  Finding = object
    motion: string
    detail: string

proc expectLanding(findings: var seq[Finding]; p: Probe; motion: string;
                   got: Landing; wantMarker: string; wantDepth: int;
                   forbidden: openArray[string]) =
  ## Record a finding unless `got` is on `wantMarker`'s line at `wantDepth`.
  ## Landing on a `forbidden` marker (a callee's `def` or body line) is named
  ## as such, because that is the defect this suite exists for.
  for f in forbidden:
    if got.line == p.marker(f):
      findings.add Finding(motion: motion, detail: p.name & ": " & motion &
        " stopped inside the call it should step over, on @m:" & f & " (" & $got & ")")
      return
  if got.line != p.marker(wantMarker) or got.depth != wantDepth:
    findings.add Finding(motion: motion, detail: p.name & ": " & motion &
      " landed on " & $got & ", want @m:" & wantMarker & " (line " &
      $p.marker(wantMarker) & ") at depth " & $wantDepth)

proc stepOverProbe(p: Probe; replayServer: string): seq[Finding] =
  ## Step Over from every call site, top level and nested, and Reverse Step
  ## Over from the line after each call. Both must stay in the caller.
  ##
  ## Each direction opens its own session at its own starting line. Chaining
  ## the reverse motion onto the forward one's landing would test Reverse
  ## Step Over from wherever Step Over stopped, which on a defective
  ## recording is the callee's `def` line, not the line after the call.
  const levels = [
    # call site, line after it, the callee's lines (forbidden landings)
    ("top_call", "top_after", @["outer_def", "outer_call", "outer_after",
      "middle_def", "middle_call", "middle_after", "inner_def", "inner_body"]),
    ("outer_call", "outer_after", @["middle_def", "middle_call",
      "middle_after", "inner_def", "inner_body"]),
    ("middle_call", "middle_after", @["inner_def", "inner_body"])]
  for (callSite, after, callee) in levels:
    block forward:
      let (s, start) = p.openAt(replayServer, callSite)
      let over = s.move("next")
      result.expectLanding(p, "Step Over", over, after, start.depth, callee)
    block backward:
      let (s, start) = p.openAt(replayServer, after)
      let back = s.move("reverse-next")
      result.expectLanding(p, "Reverse Step Over", back, callSite, start.depth, callee)

proc stepIntoProbe(p: Probe; replayServer: string): seq[Finding] =
  ## The vacuity guard: from the same call sites Step Over skips, Step Into
  ## enters `outer`, then `middle`, then `inner`, each on its definition line
  ## one frame deeper. Three distinct callee frames, each really entered.
  let (s, start) = p.openAt(replayServer, "top_call")
  var depth = start.depth
  for (callee, def, next) in [("outer", "outer_def", "outer_call"),
                              ("middle", "middle_def", "middle_call"),
                              ("inner", "inner_def", "")]:
    let entered = s.move("step-in")
    inc depth
    if entered.function != callee:
      result.add Finding(motion: "Step Into", detail: p.name &
        ": Step Into did not enter " & callee & ": " & $entered)
      return
    result.expectLanding(p, "Step Into", entered, def, depth, [])
    if next.len > 0:
      let walked = s.move("next")
      result.expectLanding(p, "Step Over", walked, next, depth, [])

proc reverseStepIntoProbe(p: Probe; replayServer: string): seq[Finding] =
  ## Reverse Step Into from the line right after a call enters that call at
  ## its last step: `inner`'s body line, or its `end` line where the
  ## language records one (Ruby does, JavaScript does not).
  let (s, start) = p.openAt(replayServer, "middle_after")
  let back = s.move("reverse-step-in")
  let last = if "inner_end" in p.markers: "inner_end" else: "inner_body"
  if back.function != "inner":
    result.add Finding(motion: "Reverse Step Into", detail: p.name &
      ": Reverse Step Into from @m:middle_after did not enter inner: " & $back)
    return
  result.expectLanding(p, "Reverse Step Into", back, last, start.depth + 1, ["inner_def"])

proc report(findings: seq[Finding]): string =
  for f in findings:
    result.add "\n  " & f.detail

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "Step Over never enters the callee (Ruby, JavaScript)":

  test "test_ruby_and_js_step_over_never_enters_callee":
    let replayServer = requireReplayServer()
    for p in [recordRuby(), recordJs()]:
      for id in RequiredMarkers:
        discard p.marker(id)
      let entered = stepIntoProbe(p, replayServer)
      check entered.len == 0
      if entered.len > 0: echo "vacuity guard failed:", report(entered)
      let over = stepOverProbe(p, replayServer)
      check over.len == 0
      if over.len > 0: echo "Step Over findings:", report(over)
      let reverseIn = reverseStepIntoProbe(p, replayServer)
      check reverseIn.len == 0
      if reverseIn.len > 0: echo "Reverse Step Into findings:", report(reverseIn)

  test "negative control: a pre-fix Ruby recording fails Step Over and Reverse Step Over":
    let findings = stepOverProbe(preFixRuby(), requireReplayServer())
    echo "pre-fix findings (expected):", report(findings)
    var motions: seq[string]
    for f in findings:
      if "stopped inside the call" in f.detail and f.motion notin motions:
        motions.add f.motion
    check "Step Over" in motions
    check "Reverse Step Over" in motions
