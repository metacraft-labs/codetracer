## viewmodels/moment_jumps.nim — the moments a pane can pin, and the request
## that returns the session to one.
##
## Two commands return the session to a recorded moment, and they name
## different things (`GUI/Layout-And-Navigation/Click-Navigation.md` §2):
##
##   * `ct/calltrace-jump` names a FRAME: a call-trace row. It lands in that
##     call even when nested calls share a tick (§2.2).
##   * `ct/history-jump` names a STOP: where the session stood. Its `rrTicks`
##     is the stop's step id on a materialized recording (`db.rs`
##     `location_jump`), so it returns to that exact step.
##
## The Scratchpad pins both kinds (`GUI/Core-Panes/Scratchpad-Pane.md`
## `DM-AREQ3`; Call Trace's "Remember Moment", `Call-Trace-Pane.md`
## `DM-AREQ4`), and the Call Trace jumps by the first. Each payload is written
## here once, so a refocus and a row click cannot drift apart.

import std/[json, strutils]

import ../store/types

proc frameDepth(location: Location): int =
  ## The frame's depth a call jump names.
  # MUTATION ARM (DM-M3 rework, `run-dm-m3-m4-mutations.py`):
  # `-d:dmM3FalsifyDropFrameDepth` sends every call jump without its depth,
  # so of the frames sharing a tick the outermost is named;
  # `test_scratchpad_moment_refocus_vm`'s rr case must turn RED under it.
  when defined(dmM3FalsifyDropFrameDepth): 0 else: location.callstackDepth

proc calltraceJumpArgs*(location: Location; rrTicks: uint64;
                        codeGeneration: int): JsonNode =
  ## The `ct/calltrace-jump` payload for the call at `location`, starting at
  ## `rrTicks`.
  ##
  ## THE ONE PLACE this payload is written. A calltrace row's jump
  ## (`doubleClickEntry`), a search result's (`jumpToSearchResult`) and a
  ## remembered call's refocus (`momentJumpRequest`) all go through it, so
  ## they cannot drift apart again: the search result's used to be
  ## `{rrTicks}` alone, which names a moment rather than a frame
  ## (`Click-Navigation.md` §2.2 — the frame's `callstackDepth` is what tells
  ## the frames that share a tick apart).
  ##
  ## The backend deserialises it as its `Location` struct
  ## (`src/db-backend/src/task.rs`), so the keys are that struct's camelCase
  ## field names — `path`, not `file` — with the high-level pair mirroring
  ## the primary path and line. `replayPosition` is a native row's exact
  ## stop, which the replay worker stamped on the row and needs back: on a
  ## native recording `rrTicks` and `callstackDepth` are shared by every stop
  ## between two recorded events (MCR) or in branch-free code (rr), so
  ## without it two sibling calls of one function cannot be told apart
  ## (Click-Navigation.md §3.3). It is empty for every other row.
  ## `codeGeneration` is not a `Location` field; the backend's `Location` is
  ## deliberately not `deny_unknown_fields`, so the extra key reaches the
  ## handler without being refused.
  %*{
    "path": location.file,
    "line": location.line,
    "highLevelPath": location.file,
    "highLevelLine": location.line,
    "rrTicks": rrTicks,
    "callstackDepth": frameDepth(location),
    "sourceGeneration": location.sourceGeneration,
    "sourceDigest": location.sourceDigest,
    "codeGeneration": codeGeneration,
    "replayPosition": location.replayPosition,
  }

proc stopJumpArgs*(location: Location; rrTicks: uint64): JsonNode =
  ## The `ct/history-jump` payload that returns to a STOP: a flat `Location`
  ## (the command deserialises one), whose `rrTicks` is what the backend
  ## navigates by — and REQUIRES: a payload without it is refused rather
  ## than seeking to the first step (codetracer#698, `no_source_vm`).
  %*{
    "path": location.file,
    "line": location.line,
    "highLevelPath": location.file,
    "highLevelLine": location.line,
    "rrTicks": rrTicks,
    "callstackDepth": location.callstackDepth,
    "sourceGeneration": location.sourceGeneration,
    "sourceDigest": location.sourceDigest,
    "replayPosition": location.replayPosition,
  }

proc pinnedKey(key: string): string =
  ## The frame identity a pin records.
  # MUTATION ARM (DM-M3 verification `test_scratchpad_moment_pin_and_refocus_e2e`):
  # `-d:dmM3FalsifyDropMomentCallKey` pins every moment without its frame
  # identity, as a capture site that forgot `callKey` would. The real-engine
  # suite `test_scratchpad_moment_refocus_vm.nim` must FAIL built this way.
  when defined(dmM3FalsifyDropMomentCallKey): "" else: key

proc callMomentOf*(line: CallLine): ScratchpadMoment =
  ## The moment a call-trace row names: its frame (`callKey`, and the
  ## location with its depth and replay position), its entry tick and its
  ## function. What "Remember Moment" pins (`DM-AREQ4` Observation 2) and
  ## what a call argument's value is pinned at — an argument is the call's
  ## value at entry, not the session's value now.
  ScratchpadMoment(
    captured: true, kind: smkCall, rrTicks: line.rrTicks,
    callKey: pinnedKey(line.callKey),
    functionName: (if line.name.len > 0: line.name else: line.displayName),
    location: line.location, codeGeneration: line.codeGeneration)

proc stopMomentOf*(debugger: DebuggerState;
                   stop: StopLocation): ScratchpadMoment =
  ## The moment the session stands at: the debugger's position, with the
  ## call it is in and that call's function from the stop the last move
  ## reported (`ReplayDataStore.stop`). Not `captured` when the session has
  ## no position yet — no file — because a refocus to it would name tick 0
  ## rather than the moment the user saw.
  let file =
    if debugger.location.file.len > 0: debugger.location.file else: stop.path
  if file.len == 0:
    return ScratchpadMoment(captured: false)
  var location = debugger.location
  location.file = file
  if location.line == 0:
    location.line = stop.line
  ScratchpadMoment(
    captured: true, kind: smkStop, rrTicks: debugger.rrTicks,
    callKey: pinnedKey(stop.key), functionName: stop.functionName, location: location)

proc tickMomentOf*(rrTicks: uint64; location: Location;
                   functionName = ""; callKey = ""): ScratchpadMoment =
  ## A stop named by its tick — a value-history entry's, a trace-log row's
  ## or an event's moment — returned to with `ct/history-jump` like any stop.
  ScratchpadMoment(captured: true, kind: smkStop, rrTicks: rrTicks,
                   functionName: functionName, callKey: callKey,
                   location: location)

proc momentJumpRequest*(moment: ScratchpadMoment):
    tuple[command: string; args: JsonNode] =
  ## The request that returns the session to `moment`; `("", nil)` for a
  ## moment that was never captured.
  if not moment.captured:
    return ("", nil)
  # MUTATION ARM (DM-M3 verification `test_scratchpad_moment_pin_and_refocus_e2e`):
  # `-d:dmM3FalsifyDropMomentTicks` sends every refocus without the pinned
  # tick, as a moment that lost `rrTicks` would. The real-engine suite
  # `test_scratchpad_moment_refocus_vm.nim` must FAIL built this way; a
  # green run under the define means its assertions measure nothing.
  let ticks =
    when defined(dmM3FalsifyDropMomentTicks): 0'u64 else: moment.rrTicks
  case moment.kind
  of smkCall:
    ("ct/calltrace-jump",
     calltraceJumpArgs(moment.location, ticks, moment.codeGeneration))
  of smkStop:
    ("ct/history-jump", stopJumpArgs(moment.location, ticks))

proc sameMoment*(a, b: ScratchpadMoment): bool =
  ## Whether two pins name the same point in the recording: same kind, same
  ## tick, same frame and (for a native row) the same exact stop.
  a.captured and b.captured and a.kind == b.kind and a.rrTicks == b.rrTicks and
    a.callKey == b.callKey and
    a.location.replayPosition == b.location.replayPosition

proc momentLabel*(moment: ScratchpadMoment): string =
  ## `function @ file:line · tick N` — what a moment entry shows, so the user
  ## can tell two pins apart without refocusing (`DM-AREQ3` Observation 4).
  if not moment.captured:
    return ""
  var parts: seq[string] = @[]
  if moment.functionName.len > 0:
    parts.add moment.functionName
  if moment.location.file.len > 0:
    parts.add moment.location.file & ":" & $moment.location.line
  result = parts.join(" @ ")
  if result.len > 0:
    result.add " · "
  result.add "tick " & $moment.rrTicks
