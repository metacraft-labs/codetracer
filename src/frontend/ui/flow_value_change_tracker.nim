## Pure inline Flow value change tracker.
##
## Tracks the previously rendered inline Flow chip text per
## `(filePath, line, expressionName)` so that when the user steps across loop
## iterations or moves execution position, ONLY chips whose displayed value
## actually changed receive the brief subtle `.ct-omni-value-changed` flash
## class.
##
## Deliberately has no DOM/JS imports so it compiles on both C and JS backends
## and can be unit-tested headlessly.

import std/tables

const
  FlowValueChangedClass* = "ct-omni-value-changed"
  FlowValueFlashPreserveMs* = 350.0
    ## Grace window (ms) during which a rapid DOM redraw of the exact same newly
    ## changed value (e.g. optimistic loop-arrow render followed ~30–120ms later
    ## by authoritative `ct/updated-flow` redraw) preserves `.ct-omni-value-changed`
    ## instead of snuffing out the flash immediately after it starts.

type
  FlowValueSlotKey* = tuple[filePath: string, line: int, name: string]

  FlowValueChangeTracker* = object
    recordingId*: string
    lastRendered*: Table[FlowValueSlotKey, string]
    lastChangedAtMs*: Table[FlowValueSlotKey, float]

proc initFlowValueChangeTracker*(recordingId = ""): FlowValueChangeTracker =
  FlowValueChangeTracker(
    recordingId: recordingId,
    lastRendered: initTable[FlowValueSlotKey, string](),
    lastChangedAtMs: initTable[FlowValueSlotKey, float](),
  )

proc syncRecording*(tracker: var FlowValueChangeTracker; recordingId: string) =
  ## Reset cached baselines whenever a new recording loads so stale values
  ## from a previous trace do not flash unrelated lines on first open.
  if tracker.recordingId != recordingId:
    tracker.recordingId = recordingId
    tracker.lastRendered.clear()
    tracker.lastChangedAtMs.clear()

proc clearFile*(tracker: var FlowValueChangeTracker; filePath: string) =
  ## Drop cached slots for `filePath` (e.g. after source reload or tab close).
  var toDelete: seq[FlowValueSlotKey] = @[]
  for k in tracker.lastRendered.keys:
    if k.filePath == filePath:
      toDelete.add(k)
  for k in toDelete:
    tracker.lastRendered.del(k)
    tracker.lastChangedAtMs.del(k)

proc observeChipValue*(tracker: var FlowValueChangeTracker;
                       filePath: string; line: int; name: string;
                       displaySignature: string;
                       nowMs: float = -1.0): bool =
  ## Record `displaySignature` for `(filePath, line, name)` and return `true`
  ## iff a previously rendered baseline existed at this slot AND differed from
  ## `displaySignature` (or was freshly changed within `FlowValueFlashPreserveMs`
  ## when `nowMs >= 0`, so rapid post-step flow redraws do not extinguish the
  ## subtle flash prematurely).
  if filePath.len == 0 or line <= 0 or name.len == 0:
    return false
  let key: FlowValueSlotKey = (filePath: filePath, line: line, name: name)
  if tracker.lastRendered.hasKey(key):
    let prev = tracker.lastRendered[key]
    if prev != displaySignature:
      tracker.lastRendered[key] = displaySignature
      if nowMs >= 0.0:
        tracker.lastChangedAtMs[key] = nowMs
      return true
    if nowMs >= 0.0 and tracker.lastChangedAtMs.hasKey(key):
      let elapsed = nowMs - tracker.lastChangedAtMs[key]
      if elapsed >= 0.0 and elapsed <= FlowValueFlashPreserveMs:
        return true
      tracker.lastChangedAtMs.del(key)
    return false
  tracker.lastRendered[key] = displaySignature
  false
