## Cross-language debugger-motion conformance harness.
##
## Every language CodeTracer records ships a port of one reference program,
## `motion_reference`, in its recorder's `test-programs/motion_reference/`.
## Each port has the same phases, the same calls and the same `@m:<id>`
## marker comments on the lines that matter, plus a `capabilities.json` that
## names the corner cases the language cannot express. This module records a
## port with the language's real recorder, replays the recording with the real
## `replay-server`, and drives the debugger motions through `DebugControlsVM`
## (`invokeToolbarStep`, the path a toolbar click takes). Every landing is
## checked as `(file, line, function, depth)` against the marker map, so one
## script asserts the same contract for every language:
##
## =====  ==================================================================
## C1     straight-line statements, forward and back
## C2     a simple call: Step Over / Reverse Step Over never enter it, Step
##        Into enters it on its definition line, Reverse Step Into from the
##        line after it enters it at its last step
## C3     three frames deep: Step Out and Reverse Step Out move exactly one
##        frame
## C4     a leaf call
## C5     sibling calls and a call whose arguments are calls
## C6     direct and mutual recursion: frame identity is depth, not name
## C7     an early return and a branch never taken
## C8     loops with continue, break, nesting and zero iterations
## C9     a callback called by a helper            (capability `closures`)
## C10    an exception unwound through two frames  (capability `exceptions`)
## C11    a call into another file                 (capability `multi_file`)
## C12    statements sharing a line                (capability `column_aware`)
## C13    trace start and trace end
## =====  ==================================================================
##
## A case the port's capabilities rule out is reported as NOT APPLICABLE with
## the rationale the manifest gives; it is never silently skipped, and a
## missing marker for an applicable case is a failure.
##
## Nothing here is mocked: the recorders, the replay-server and the
## ViewModel stack are the real ones.

import std/[json, options, os, osproc, sequtils, strutils, tables]

import ../../headless_session
import ../../viewmodels/debug_controls_vm
import ../../../../common/replay_server_path

type
  MarkerSite* = object
    file*: string   ## basename of the port file holding the marker
    line*: int

  Port* = object
    ## One language's `motion_reference`, ready to replay.
    language*: string
    dir*: string                    ## the port directory
    entry*: string                  ## the entry file's basename
    recording*: string              ## the recording directory
    capabilities*: Table[string, bool]
    unsupported*: Table[string, string]
    names*: Table[string, string]   ## canonical function name -> this port's
    markers*: Table[string, MarkerSite]

  Landing* = object
    file*: string       ## basename of the landed file
    line*: int
    function*: string
    depth*: int

  Finding* = object
    caseId*: string
    detail*: string

  CaseResult* = object
    caseId*: string
    applicable*: bool
    note*: string             ## the manifest's rationale when not applicable
    assertions*: int
    findings*: seq[Finding]

proc `$`*(l: Landing): string =
  l.file & ":" & $l.line & " in " & l.function & " at depth " & $l.depth

# ---------------------------------------------------------------------------
# Ports: manifest and markers
# ---------------------------------------------------------------------------

proc readMarkers(dir: string; files: seq[string]): Table[string, MarkerSite] =
  ## `@m:<id>` -> (file, 1-based line) across every port file. An id must
  ## appear exactly once in the whole port.
  for file in files:
    var lineNo = 0
    for line in lines(dir / file):
      inc lineNo
      let at = line.find("@m:")
      if at < 0:
        continue
      var id = ""
      for c in line[at + 3 .. ^1]:
        if c in IdentChars: id.add c
        else: break
      doAssert id.len > 0, "empty marker at " & file & ":" & $lineNo
      doAssert id notin result, "duplicate marker @m:" & id & " in " & dir
      result[id] = MarkerSite(file: file, line: lineNo)

proc loadPort*(language, dir: string): Port =
  ## Read a port's `capabilities.json` and markers. Raises when either is
  ## missing: a port without a manifest cannot say which cases apply.
  let manifestPath = dir / "capabilities.json"
  if not fileExists(manifestPath):
    raise newException(IOError, "motion_reference port for " & language &
      " has no capabilities.json at " & manifestPath)
  let manifest = parseFile(manifestPath)
  result.language = language
  result.dir = dir
  result.entry = manifest["entry"].getStr
  var files: seq[string]
  for f in manifest["files"]: files.add f.getStr
  doAssert result.entry in files, "entry " & result.entry & " not in files"
  for key, value in manifest["capabilities"].pairs:
    result.capabilities[key] = value.getBool
  if manifest.hasKey("names"):
    # A port whose language spells a function differently (JavaScript's
    # `isEven`, Ruby's `even?`) maps the canonical snake_case name to its own.
    for key, value in manifest["names"].pairs:
      result.names[key] = value.getStr
  if manifest.hasKey("unsupported"):
    for key, value in manifest["unsupported"].pairs:
      result.unsupported[key] = value.getStr
  for key, enabled in result.capabilities:
    if not enabled:
      doAssert result.unsupported.getOrDefault(key).len > 0,
        language & ": capability `" & key & "` is off without a rationale"
  result.markers = readMarkers(dir, files)

proc site*(p: Port; id: string): MarkerSite =
  if id notin p.markers:
    raise newException(KeyError, p.language & ": marker @m:" & id &
      " missing from the motion_reference port at " & p.dir)
  p.markers[id]

proc fn*(p: Port; canonical: string): string =
  ## This port's name for the canonical function `canonical`.
  p.names.getOrDefault(canonical, canonical)

proc capable*(p: Port; capability: string): bool =
  p.capabilities.getOrDefault(capability, false)

# ---------------------------------------------------------------------------
# Sessions and motions
# ---------------------------------------------------------------------------

proc requireReplayServer*(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

proc landingOf(s: HeadlessDebugSession): Landing =
  let loc = s.lastCompleteMoveEvent{"body", "location"}
  if loc.isNil:
    return Landing(file: s.getCurrentFile().extractFilename,
                   line: s.getCurrentLine(), depth: -1)
  Landing(file: loc{"path"}.getStr.extractFilename,
          line: loc{"line"}.getInt,
          function: loc{"functionName"}.getStr,
          depth: loc{"callstackDepth"}.getInt)

proc tryMove*(s: HeadlessDebugSession; actionId: string): Option[Landing] =
  ## Click one toolbar motion. `none` when nothing moved: the ViewModel
  ## refused the action (it is not available at this stop) or the engine
  ## answered without a `ct/complete-move`. The native backend's `send`
  ## blocks until the engine answers, so a performed motion's events are
  ## already queued when `invokeToolbarStep` returns; waiting for an event
  ## that is not queued would hang, so that is reported instead.
  let vm = s.session.debugControlsVM
  doAssert not vm.isNil, "the session has no DebugControlsVM"
  let queuedBefore = s.backend.eventQueue.len
  when defined(motionMutationSwapReverseInto):
    # Negative control (`-d:motionMutationSwapReverseInto`): Reverse Step
    # Into is sent as Reverse Step Over. The C2/C4/C5/C7/C11 Reverse Step
    # Into assertions must then fail; a harness that stays green under this
    # mutation is not checking that motion.
    vm.invokeToolbarStep(if actionId == "reverse-step-in": "reverse-next" else: actionId)
  else:
    vm.invokeToolbarStep(actionId)
  var moved = false
  for i in queuedBefore ..< s.backend.eventQueue.len:
    if s.backend.eventQueue[i].getOrDefault("event").getStr("") == "ct/complete-move":
      moved = true
  if not moved:
    return none(Landing)
  s.consumeNextCompleteMove()
  some(s.landingOf())

proc move*(s: HeadlessDebugSession; actionId: string): Landing =
  let landed = s.tryMove(actionId)
  if landed.isNone:
    raise newException(ValueError, actionId & " did not move the session")
  landed.get

proc at*(p: Port; l: Landing; id: string): bool =
  let m = p.site(id)
  l.file == m.file and l.line == m.line

proc openAt*(p: Port; replayServer, id: string; occurrence = 1;
             maxHops = 5000): (HeadlessDebugSession, Landing) =
  ## Open the recording and Step Into, one step at a time, to the
  ## `occurrence`-th step on marker `id`'s line. Step Into visits every step,
  ## so this reaches the line whatever the recorder's frame order.
  let s = newHeadlessDebugSession(p.recording, replayServer)
  var here = s.landingOf()
  var seen = if p.at(here, id): 1 else: 0
  var hops = 0
  while seen < occurrence:
    inc hops
    if hops > maxHops:
      raise newException(ValueError, p.language & ": never reached occurrence " &
        $occurrence & " of @m:" & id & " in " & $maxHops & " steps")
    here = s.move("step-in")
    if p.at(here, id): inc seen
  (s, here)

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

type Checker = object
  port: Port
  res: CaseResult

proc newChecker(p: Port; caseId: string): Checker =
  Checker(port: p, res: CaseResult(caseId: caseId, applicable: true))

proc fail(c: var Checker; detail: string) =
  c.res.findings.add Finding(caseId: c.res.caseId,
    detail: c.port.language & " " & c.res.caseId & ": " & detail)

proc expectAt(c: var Checker; motion: string; got: Landing; id: string;
              depth = int.low; function = ""; forbidden: openArray[string] = []) =
  ## One assertion: `got` is on marker `id` (and at `depth` / in `function`
  ## when given). Landing on a `forbidden` marker is named as such.
  inc c.res.assertions
  for f in forbidden:
    if c.port.at(got, f):
      c.fail(motion & " stopped on @m:" & f & ", inside a call it must not enter (" & $got & ")")
      return
  var wrong: seq[string]
  if not c.port.at(got, id):
    let m = c.port.site(id)
    wrong.add "want @m:" & id & " (" & m.file & ":" & $m.line & ")"
  if depth != int.low and got.depth != depth:
    wrong.add "want depth " & $depth
  if function.len > 0 and got.function != c.port.fn(function):
    wrong.add "want function " & c.port.fn(function)
  if wrong.len > 0:
    c.fail(motion & " landed on " & $got & "; " & wrong.join(", "))

proc expectTrue(c: var Checker; ok: bool; detail: string) =
  inc c.res.assertions
  if not ok: c.fail(detail)

template guarded(c: var Checker; body: untyped) =
  ## A motion that raises (no move, a marker missing) is a finding of the
  ## case, not an abort of the whole run.
  try:
    body
  except CatchableError as e:
    c.fail("aborted: " & e.msg)

proc notApplicable(p: Port; caseId, capability: string): CaseResult =
  CaseResult(caseId: caseId, applicable: false,
    note: "capability `" & capability & "` off: " &
      p.unsupported.getOrDefault(capability, "(no rationale)"))

# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------

proc overAndBack(c: var Checker; rs, callSite, after: string;
                 callee: openArray[string]) =
  ## Step Over from `callSite` lands on `after` at the same depth, and
  ## Reverse Step Over from `after` lands on `callSite`. Each direction
  ## starts in its own session at its own line, so a defective forward
  ## landing cannot hide a defective reverse one.
  let p = c.port
  c.guarded:
    let (s, start) = p.openAt(rs, callSite)
    c.expectAt("Step Over from @m:" & callSite, s.move("next"), after,
      start.depth, forbidden = callee)
  c.guarded:
    let (s, start) = p.openAt(rs, after)
    c.expectAt("Reverse Step Over from @m:" & after, s.move("reverse-next"),
      callSite, start.depth, forbidden = callee)

proc intoAndBackInto(c: var Checker; rs, callSite, after, function, defId,
                     lastId: string) =
  ## Step Into from `callSite` enters `function` on `defId` one frame
  ## deeper; Reverse Step Into from `after` enters it at `lastId`, its last
  ## step before returning.
  let p = c.port
  c.guarded:
    let (s, start) = p.openAt(rs, callSite)
    c.expectAt("Step Into from @m:" & callSite, s.move("step-in"), defId,
      start.depth + 1, function)
  c.guarded:
    let (s, start) = p.openAt(rs, after)
    c.expectAt("Reverse Step Into from @m:" & after, s.move("reverse-step-in"),
      lastId, start.depth + 1, function)

proc caseC1(p: Port; rs: string): CaseResult =
  var c = newChecker(p, "C1")
  let order = ["straight_a", "straight_b", "straight_c", "straight_return"]
  c.guarded:
    let (s, start) = p.openAt(rs, order[0])
    for id in order[1 .. ^1]:
      c.expectAt("Step Over", s.move("next"), id, start.depth)
    for i in countdown(order.len - 2, 0):
      c.expectAt("Reverse Step Over", s.move("reverse-next"), order[i], start.depth)
  c.res

proc caseC2(p: Port; rs: string): CaseResult =
  var c = newChecker(p, "C2")
  let callee = ["simple_def", "simple_body", "simple_return"]
  c.overAndBack(rs, "call_simple", "after_simple", callee)
  c.intoAndBackInto(rs, "call_simple", "after_simple", "simple",
    "simple_def", "simple_return")
  c.res

proc caseC3(p: Port; rs: string): CaseResult =
  ## From inside `inner` (three frames below the phase): Step Out lands in
  ## `middle` after the call; Reverse Step Out lands on the call site in
  ## `middle`, then in `outer`, then in the phase, one frame per click.
  var c = newChecker(p, "C3")
  c.guarded:
    let (s, start) = p.openAt(rs, "inner_return")
    c.expectAt("Step Out from @m:inner_return", s.move("step-out"),
      "middle_return", start.depth - 1, "middle")
  c.guarded:
    let (s, start) = p.openAt(rs, "inner_return")
    c.expectAt("Reverse Step Out from @m:inner_return", s.move("reverse-step-out"),
      "middle_call_inner", start.depth - 1, "middle")
    c.expectAt("Reverse Step Out from @m:middle_call_inner", s.move("reverse-step-out"),
      "outer_call_middle", start.depth - 2, "outer")
    c.expectAt("Reverse Step Out from @m:outer_call_middle", s.move("reverse-step-out"),
      "call_outer", start.depth - 3, "phase_nested")
  c.overAndBack(rs, "call_outer", "after_outer",
    ["outer_def", "outer_call_middle", "outer_return", "middle_def",
     "middle_call_inner", "middle_return", "inner_def", "inner_return"])
  c.res

proc caseC4(p: Port; rs: string): CaseResult =
  var c = newChecker(p, "C4")
  c.overAndBack(rs, "call_leaf", "after_leaf", ["leaf_def", "leaf_return"])
  c.intoAndBackInto(rs, "call_leaf", "after_leaf", "leaf", "leaf_def", "leaf_return")
  c.res

proc caseC5(p: Port; rs: string): CaseResult =
  ## The whole `combine(left(x), right(y))` line is one Step Over; Reverse
  ## Step Into from the next line enters the LAST callee to return,
  ## `combine`, not an argument call.
  var c = newChecker(p, "C5")
  c.overAndBack(rs, "call_combine", "after_combine",
    ["left_def", "left_return", "right_def", "right_return", "combine_def",
     "combine_return"])
  c.guarded:
    let (s, start) = p.openAt(rs, "after_combine")
    c.expectAt("Reverse Step Into from @m:after_combine", s.move("reverse-step-in"),
      "combine_return", start.depth + 1, "combine")
  c.res

proc caseC6(p: Port; rs: string): CaseResult =
  ## `fact(3)` -> `fact(2)` -> `fact(1)`. From the base case, Reverse Step
  ## Out exits ONE level, to the recursive call site one frame up — not to
  ## the phase. Step Over from a recursive call site never stops in a
  ## deeper `fact`.
  var c = newChecker(p, "C6")
  c.guarded:
    let (s, start) = p.openAt(rs, "fact_base_return")
    let up = s.move("reverse-step-out")
    c.expectAt("Reverse Step Out from fact's base case", up, "fact_recurse",
      start.depth - 1, "fact")
    let up2 = s.move("reverse-step-out")
    c.expectAt("Reverse Step Out again", up2, "fact_recurse", start.depth - 2, "fact")
  c.guarded:
    # The outermost fact frame's recursive call: Step Over must not stop
    # at a deeper depth on any of fact's lines.
    let (s, start) = p.openAt(rs, "fact_recurse")
    let over = s.move("next")
    c.expectTrue(over.depth <= start.depth,
      "Step Over from the outermost recursive call went deeper: " & $over &
      " (started at depth " & $start.depth & ")")
  c.guarded:
    let (s, start) = p.openAt(rs, "odd_base_return")
    let up = s.move("reverse-step-out")
    c.expectAt("Reverse Step Out from is_odd's base case", up, "even_recurse",
      start.depth - 1, "is_even")
  c.overAndBack(rs, "call_fact", "call_even",
    ["fact_def", "fact_base_test", "fact_base_return", "fact_recurse"])
  c.res

proc caseC7(p: Port; rs: string): CaseResult =
  var c = newChecker(p, "C7")
  c.guarded:
    # classify(-1): the early return is taken.
    let (s, _) = p.openAt(rs, "classify_negative_test")
    c.expectAt("Step Over at the taken branch", s.move("next"),
      "classify_early_return", function = "classify")
  c.guarded:
    # classify(7): both tests fail, the final return runs; the untaken
    # returns are never landed on.
    let (s, start) = p.openAt(rs, "classify_negative_test", occurrence = 2)
    c.expectAt("Step Over past an untaken branch", s.move("next"),
      "classify_zero_test", start.depth, forbidden = ["classify_early_return"])
    c.expectAt("Step Over past an untaken branch", s.move("next"),
      "classify_final_return", start.depth, forbidden = ["classify_zero_return"])
  c.guarded:
    let (s, start) = p.openAt(rs, "call_classify_positive")
    c.expectAt("Reverse Step Into after the early-return call",
      s.move("reverse-step-in"), "classify_early_return", start.depth + 1, "classify")
  c.guarded:
    # The fall-through call's last step is its final return, or, in a
    # language that steps onto the closing line on return (Ruby's `end`),
    # that line, which such a port marks `classify_end`.
    let last = if "classify_end" in p.markers: "classify_end" else: "classify_final_return"
    let (s, start) = p.openAt(rs, "after_classify")
    c.expectAt("Reverse Step Into after the fall-through call",
      s.move("reverse-step-in"), last, start.depth + 1, "classify")
  c.res

proc caseC8(p: Port; rs: string): CaseResult =
  ## Step Over from the loop initialisation to the line after the loops, and
  ## Reverse Step Over back. The exact header steps differ by language, so
  ## the contract is stated over the sequence: one depth throughout, the
  ## counts each marker's line must be visited, the zero-iteration body
  ## never, and the reverse walk is the forward walk reversed.
  var c = newChecker(p, "C8")
  c.guarded:
    let (s, start) = p.openAt(rs, "loop_init")
    var forward = @[start]
    var hops = 0
    while not p.at(forward[^1], "after_loops"):
      inc hops
      if hops > 200:
        c.fail("Step Over never reached @m:after_loops")
        break
      forward.add s.move("next")
    c.expectTrue(forward.allIt(it.depth == start.depth),
      "Step Over left the loop's frame: " & forward.filterIt(it.depth != start.depth).mapIt($it).join("; "))
    proc visits(id: string): int = forward.countIt(p.at(it, id))
    c.expectTrue(visits("loop_body") == 2, "loop body visited " & $visits("loop_body") & " times, want 2 (i = 0, 2)")
    c.expectTrue(visits("loop_continue") == 1, "continue visited " & $visits("loop_continue") & " times, want 1")
    c.expectTrue(visits("loop_break") == 1, "break visited " & $visits("loop_break") & " times, want 1")
    c.expectTrue(visits("nested_body") == 4, "nested body visited " & $visits("nested_body") & " times, want 4")
    c.expectTrue(visits("zero_loop_body") == 0, "the zero-iteration loop body was landed on")
    var backward = @[forward[^1]]
    for i in 1 ..< forward.len:
      backward.add s.move("reverse-next")
    var mismatch = -1
    for i in 0 ..< forward.len:
      let f = forward[forward.len - 1 - i]
      if backward[i].line != f.line or backward[i].depth != f.depth:
        mismatch = i
        break
    c.expectTrue(mismatch < 0, "Reverse Step Over does not retrace Step Over: at reverse step " &
      $mismatch & " got " & (if mismatch >= 0: $backward[mismatch] else: "") &
      ", want " & (if mismatch >= 0: $forward[forward.len - 1 - mismatch] else: ""))
  c.res

proc caseC9(p: Port; rs: string): CaseResult =
  if not p.capable("closures"): return p.notApplicable("C9", "closures")
  var c = newChecker(p, "C9")
  c.overAndBack(rs, "call_apply", "after_apply",
    ["apply_def", "apply_first_call", "apply_second_call", "closure_body"])
  c.guarded:
    let (s, start) = p.openAt(rs, "apply_first_call")
    let entered = s.move("step-in")
    c.expectAt("Step Into the callback", entered, "closure_body", start.depth + 1)
  c.res

proc caseC10(p: Port; rs: string): CaseResult =
  if not p.capable("exceptions"): return p.notApplicable("C10", "exceptions")
  var c = newChecker(p, "C10")
  let unwound = ["mid_pass_def", "mid_pass_call", "mid_pass_unreached",
    "deep_throw_def", "deep_throw_raise", "catch_unreached"]
  c.guarded:
    let (s, start) = p.openAt(rs, "catch_call")
    let over = s.move("next")
    inc c.res.assertions
    if not (p.at(over, "catch_except") or p.at(over, "catch_handler")) or
        over.depth != start.depth:
      c.fail("Step Over across the throwing call landed on " & $over &
        "; want the handler (@m:catch_except or @m:catch_handler) at depth " & $start.depth)
    for f in unwound:
      if p.at(over, f): c.fail("Step Over stopped in the unwound frames on @m:" & f)
    let back = s.move("reverse-next")
    c.expectAt("Reverse Step Over from the handler", back, "catch_call", start.depth,
      forbidden = unwound)
  c.guarded:
    let (s, start) = p.openAt(rs, "deep_throw_raise")
    c.expectAt("Reverse Step Out from the raise", s.move("reverse-step-out"),
      "mid_pass_call", start.depth - 1, "mid_pass")
  c.overAndBack(rs, "call_catch_site", "after_catch_site",
    @["catch_site_def", "catch_try", "catch_call", "catch_except", "catch_handler"] & @unwound)
  c.res

proc caseC11(p: Port; rs: string): CaseResult =
  if not p.capable("multi_file"): return p.notApplicable("C11", "multi_file")
  var c = newChecker(p, "C11")
  c.overAndBack(rs, "call_helper", "after_helper",
    ["helper_def", "helper_body", "helper_return"])
  c.intoAndBackInto(rs, "call_helper", "after_helper", "helper_scale",
    "helper_def", "helper_return")
  c.guarded:
    # The editor follows the motion into the other file.
    let (s, _) = p.openAt(rs, "call_helper")
    discard s.move("step-in")
    c.expectTrue(s.getCurrentFile().extractFilename == p.site("helper_def").file,
      "after Step Into the session's current file is " & s.getCurrentFile() &
      ", want " & p.site("helper_def").file)
  c.res

proc caseC12(p: Port; rs: string): CaseResult =
  if not p.capable("column_aware"): return p.notApplicable("C12", "column_aware")
  var c = newChecker(p, "C12")
  c.guarded:
    let (s, start) = p.openAt(rs, "same_line")
    c.expectAt("Step Over a line of three statements", s.move("next"),
      "after_same_line", start.depth)
  c.guarded:
    let (s, _) = p.openAt(rs, "same_line")
    let col0 = s.getCurrentColumn()
    s.stepOverStatement()
    let col1 = s.getCurrentColumn()
    c.expectTrue(s.getCurrentLine() == p.site("same_line").line and col0.isSome and
      col1.isSome and col1.get > col0.get,
      "Step Over Statement did not advance along @m:same_line: line " &
      $s.getCurrentLine() & ", columns " & $col0 & " -> " & $col1)
    s.stepBackStatement()
    c.expectTrue(s.getCurrentColumn() == col0 and s.getCurrentLine() == p.site("same_line").line,
      "Reverse Step Over Statement did not return to the line's first statement: column " &
      $s.getCurrentColumn() & ", want " & $col0)
  c.res

proc caseC13(p: Port; rs: string): CaseResult =
  ## At the first step every reverse motion keeps the position; at the last
  ## step every forward motion does. "Keeps" allows either answer an engine
  ## may give: no move at all, or a move that lands on the same step. The
  ## step is identified by its tick, because neighbouring steps can share a
  ## line (a module's first step and its top-level frame's first step do).
  var c = newChecker(p, "C13")
  c.guarded:
    let s = newHeadlessDebugSession(p.recording, rs)
    # A session opens at the program's entry, which need not be the
    # recording's first step; Reverse Continue (no breakpoints) runs back to
    # it. Repeat until it stops moving, bounded, so a motion that never
    # settles is a finding rather than a hang.
    var first = s.getCurrentRRTicks()
    for _ in 0 ..< 5:
      discard s.tryMove("reverse-continue")
      if s.getCurrentRRTicks() == first: break
      first = s.getCurrentRRTicks()
    c.expectTrue(s.getCurrentRRTicks() == first,
      "Reverse Continue never settled at the start of the recording")
    for action in ["reverse-next", "reverse-step-in", "reverse-step-out", "reverse-continue"]:
      let landed = s.tryMove(action)
      c.expectTrue(s.getCurrentRRTicks() == first,
        action & " at the first step (tick " & $first & ") moved to tick " &
        $s.getCurrentRRTicks() & (if landed.isSome: " (" & $landed.get & ")" else: ""))
    # The engine is still alive: a forward step from the start moves.
    discard s.move("step-in")
    c.expectTrue(s.getCurrentRRTicks() > first,
      "a forward step after the boundary probes did not move past tick " & $first)
  c.guarded:
    let s = newHeadlessDebugSession(p.recording, rs)
    var last = s.getCurrentRRTicks()
    for _ in 0 ..< 5:
      discard s.tryMove("continue")
      if s.getCurrentRRTicks() == last: break
      last = s.getCurrentRRTicks()
    c.expectTrue(s.getCurrentRRTicks() == last,
      "Continue never settled at the end of the recording")
    for action in ["next", "step-in", "step-out", "continue"]:
      let landed = s.tryMove(action)
      c.expectTrue(s.getCurrentRRTicks() == last,
        action & " at the last step (tick " & $last & ") moved to tick " &
        $s.getCurrentRRTicks() & (if landed.isSome: " (" & $landed.get & ")" else: ""))
    discard s.move("reverse-next")
    c.expectTrue(s.getCurrentRRTicks() < last,
      "a reverse step after the end-of-trace probes did not move back from tick " & $last)
  c.res

proc runConformance*(p: Port; replayServer: string): seq[CaseResult] =
  ## Every case C1..C13, in order. A case whose capability is off is
  ## reported as not applicable, with the manifest's rationale.
  for runCase in [caseC1, caseC2, caseC3, caseC4, caseC5, caseC6, caseC7,
                  caseC8, caseC9, caseC10, caseC11, caseC12, caseC13]:
    result.add runCase(p, replayServer)

proc summary*(results: seq[CaseResult]): string =
  for r in results:
    if not r.applicable:
      result.add "\n  " & r.caseId & ": NOT APPLICABLE (" & r.note & ")"
    elif r.findings.len == 0:
      result.add "\n  " & r.caseId & ": ok (" & $r.assertions & " assertions)"
    else:
      result.add "\n  " & r.caseId & ": " & $r.findings.len & " finding(s) over " &
        $r.assertions & " assertions"
      for f in r.findings:
        result.add "\n    - " & f.detail

proc totalAssertions*(results: seq[CaseResult]): int =
  for r in results: result += r.assertions

# ---------------------------------------------------------------------------
# Recording a port
# ---------------------------------------------------------------------------

proc scratchDir*(name: string): string =
  result = getTempDir() / ("ct_motion_conformance_" & name & "_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc runChecked*(cmd, workDir, what: string) =
  let (output, code) = execCmdEx(cmd, workingDir = workDir)
  if code != 0:
    raise newException(IOError, what & " failed (exit " & $code & "):\n" & output)

proc siblingRepo*(envVar, name: string): string =
  ## A recorder repository: `envVar` when set, else the sibling checkout.
  let fromEnv = getEnv(envVar, "")
  result = if fromEnv.len > 0: fromEnv
           else: currentSourcePath().parentDir / ".." / ".." / ".." / ".." / ".." / ".." / name
  result = result.normalizedPath
  if not dirExists(result):
    raise newException(IOError, "prerequisite missing: " & name & " not found at " &
      result & (if fromEnv.len == 0: " (" & envVar & " is unset)" else: ""))

proc recordRuby*(): Port =
  ## The Ruby port, recorded with the Ruby recorder's native extension from
  ## its own checkout (`CODETRACER_RUBY_RECORDER_PATH` names the repository).
  let repo = siblingRepo("CODETRACER_RUBY_RECORDER_PATH", "codetracer-ruby-recorder")
  let release = repo / "gems" / "codetracer-ruby-recorder" / "ext" / "native_tracer" /
    "target" / "release"
  var built = false
  for name in ["codetracer_ruby_recorder.so", "codetracer_ruby_recorder.bundle",
               "libcodetracer_ruby_recorder.so", "libcodetracer_ruby_recorder.bundle",
               "libcodetracer_ruby_recorder.dylib"]:
    if fileExists(release / name): built = true
  if not built:
    raise newException(IOError, "prerequisite missing: the Ruby recorder at " & repo &
      " has no built native extension in " & release &
      "; run `just build-extension` there")
  result = loadPort("ruby", repo / "test-programs" / "motion_reference")
  let ruby = findExe("ruby")
  if ruby.len == 0:
    raise newException(IOError, "prerequisite missing: no `ruby` on PATH")
  let outDir = scratchDir("ruby")
  runChecked(quoteShell(ruby) & " " &
    quoteShell(repo / "gems" / "codetracer-ruby-recorder" / "bin" / "codetracer-ruby-recorder") &
    " --out-dir " & quoteShell(outDir) & " " & quoteShell(result.entry), result.dir,
    "the Ruby recorder")
  result.recording = outDir

proc recordJavaScript*(): Port =
  ## The JavaScript port, which lives in this repository
  ## (`test-programs/motion_reference/javascript/`: JavaScript test programs
  ## have not moved to the recorder's repository), recorded with the JS
  ## recorder CLI. `CODETRACER_JS_RECORDER_PATH` names the CLI file
  ## (`packages/cli/dist/index.js`), never the repository.
  var cli = getEnv("CODETRACER_JS_RECORDER_PATH", "")
  if cli.len == 0:
    cli = siblingRepo("CODETRACER_JS_RECORDER_REPO", "codetracer-js-recorder") /
      "packages" / "cli" / "dist" / "index.js"
  if not fileExists(cli):
    raise newException(IOError, "prerequisite missing: the JS recorder CLI " & cli &
      " is not built; run `just build` in codetracer-js-recorder")
  let node = findExe("node")
  if node.len == 0:
    raise newException(IOError, "prerequisite missing: no `node` on PATH")
  let repoRoot = currentSourcePath().parentDir / ".." / ".." / ".." / ".." / ".."
  result = loadPort("javascript",
    (repoRoot / "test-programs" / "motion_reference" / "javascript").normalizedPath)
  let outDir = scratchDir("javascript")
  # The port spans two files, so it is recorded as a directory: the recorder
  # instruments and stages every file of a directory entry and runs its
  # `index.js`, which requires the entry file. A single-file entry would be
  # staged alone, and its `require("./motion_helper")` would not resolve.
  runChecked(quoteShell(node) & " " & quoteShell(cli) & " record . --out-dir " &
    quoteShell(outDir), result.dir, "the JS recorder")
  result.recording = outDir

proc recordPhp*(): Port =
  ## The PHP port, which lives in this repository
  ## (`test-programs/motion_reference/php/`), recorded with the PHP
  ## extension: `CODETRACER_PHP_RECORDER_EXTENSION` names the built
  ## `codetracer.so`, else the sibling's `ext/modules/codetracer.so`. The
  ## extension links the trace-format-nim shared library, found beside its
  ## sibling checkout.
  var ext = getEnv("CODETRACER_PHP_RECORDER_EXTENSION", "")
  if ext.len == 0:
    ext = siblingRepo("CODETRACER_PHP_RECORDER_REPO", "codetracer-php-recorder") /
      "ext" / "modules" / "codetracer.so"
  if not fileExists(ext):
    raise newException(IOError, "prerequisite missing: the PHP recorder extension " &
      ext & " is not built; run `just build` in codetracer-php-recorder")
  # The interpreter: `CODETRACER_PHP_EXE_PATH` (the variable `ct record`
  # reads for the PHP runtime), else `php` on PATH. The extension must have
  # been built against this interpreter's PHP version.
  var php = getEnv("CODETRACER_PHP_EXE_PATH", "")
  if php.len == 0: php = findExe("php")
  if php.len == 0 or not fileExists(php):
    raise newException(IOError, "prerequisite missing: no PHP interpreter " &
      "(CODETRACER_PHP_EXE_PATH unset and no `php` on PATH)")
  let traceFormatNim = siblingRepo("TRACE_FORMAT_NIM_DIR", "codetracer-trace-format-nim")
  let repoRoot = currentSourcePath().parentDir / ".." / ".." / ".." / ".." / ".."
  result = loadPort("php",
    (repoRoot / "test-programs" / "motion_reference" / "php").normalizedPath)
  let outDir = scratchDir("php")
  runChecked("env CODETRACER_ENABLED=1 CODETRACER_OUTPUT_DIR=" & quoteShell(outDir) &
    " LD_LIBRARY_PATH=" & quoteShell(traceFormatNim & ":" & getEnv("LD_LIBRARY_PATH")) &
    " " & quoteShell(php) & " -d extension=" & quoteShell(ext) & " " &
    quoteShell(result.entry), result.dir, "the PHP recorder")
  result.recording = outDir

proc recordBash*(): Port =
  ## The Bash port, which lives in this repository
  ## (`test-programs/motion_reference/bash/`), recorded with the Bash
  ## recorder from the sibling `codetracer-shell-recorders` checkout, whose
  ## `ct-shell-trace-writer` must be built (`just build` there).
  let repo = siblingRepo("CODETRACER_SHELL_RECORDERS_PATH", "codetracer-shell-recorders")
  let recorder = repo / "bash-recorder" / "codetracer-bash-recorder"
  let writer = repo / "target" / "release" / "ct-shell-trace-writer"
  if not fileExists(writer) and findExe("ct-shell-trace-writer").len == 0:
    raise newException(IOError, "prerequisite missing: " & writer &
      " is not built; run `just build` in " & repo)
  let repoRoot = currentSourcePath().parentDir / ".." / ".." / ".." / ".." / ".."
  result = loadPort("bash",
    (repoRoot / "test-programs" / "motion_reference" / "bash").normalizedPath)
  let outDir = scratchDir("bash")
  runChecked(quoteShell(recorder) & " --out-dir " & quoteShell(outDir) & " -- " &
    quoteShell(result.entry), result.dir, "the Bash recorder")
  result.recording = outDir

proc recordPython*(): Port =
  ## The Python port, recorded with the Python recorder from its own
  ## checkout. The interpreter is `CODETRACER_PYTHON_INTERPRETER`, else the
  ## recorder repo's `.venv` (`just venv && just dev` there builds it).
  let repo = siblingRepo("CODETRACER_PYTHON_RECORDER_PATH", "codetracer-python-recorder")
  result = loadPort("python", repo / "test-programs" / "motion_reference")
  var python = getEnv("CODETRACER_PYTHON_INTERPRETER", "")
  if python.len == 0: python = repo / ".venv" / "bin" / "python"
  if not fileExists(python):
    raise newException(IOError, "prerequisite missing: no Python interpreter with the " &
      "recorder at " & python & "; run `just venv && just dev` in " & repo &
      " or set CODETRACER_PYTHON_INTERPRETER")
  let outDir = scratchDir("python")
  runChecked(quoteShell(python) & " -m codetracer_python_recorder --out-dir " &
    quoteShell(outDir) & " " & quoteShell(result.entry), result.dir, "the Python recorder")
  result.recording = outDir
