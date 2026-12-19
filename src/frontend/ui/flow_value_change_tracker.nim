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
  FlowValueFlashDurationMs* = 950.0
    ## Full duration (ms) of the `.ct-omni-value-changed` CSS animation
    ## (`OMNI_VALUE_FLASH_DURATION` in `omniscience.styl`). Tracking elapsed
    ## time across the full duration lets mid-flight DOM redraws re-attach the
    ## class with a negative `animation-delay` (`-elapsedMs`) so the fade
    ## continues seamlessly instead of restarting or cutting off early.
  FlowValueFlashPreserveMs* = FlowValueFlashDurationMs
    ## Backward-compatible alias for `FlowValueFlashDurationMs`.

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

proc observeChipValueElapsed*(tracker: var FlowValueChangeTracker;
                              filePath: string; line: int; name: string;
                              displaySignature: string;
                              nowMs: float = -1.0): float =
  ## Record `displaySignature` for `(filePath, line, name)` and return the
  ## elapsed milliseconds since the active value-change flash started:
  ##   * `0.0` when a previously rendered baseline existed at this slot AND
  ##     differed from `displaySignature` (start fresh at `t = 0ms`).
  ##   * `0.0 <= elapsed < FlowValueFlashDurationMs` when a mid-flight DOM
  ##     redraw renders the same newly changed value while `nowMs >= 0`, so the
  ##     caller can apply `style.animationDelay = "-" & $elapsed & "ms"` and
  ##     continue the fade seamlessly without restarting or cutting it off.
  ##   * `-1.0` when no flash should be active (first baseline, invalid key,
  ##     unchanged past `FlowValueFlashDurationMs`, or unchanged without clock).
  if filePath.len == 0 or line <= 0 or name.len == 0:
    return -1.0
  let key: FlowValueSlotKey = (filePath: filePath, line: line, name: name)
  if tracker.lastRendered.hasKey(key):
    let prev = tracker.lastRendered[key]
    if prev != displaySignature:
      tracker.lastRendered[key] = displaySignature
      if nowMs >= 0.0:
        tracker.lastChangedAtMs[key] = nowMs
      else:
        tracker.lastChangedAtMs.del(key)
      return 0.0
    if nowMs >= 0.0 and tracker.lastChangedAtMs.hasKey(key):
      let elapsed = nowMs - tracker.lastChangedAtMs[key]
      if elapsed >= 0.0 and elapsed < FlowValueFlashDurationMs:
        return elapsed
      tracker.lastChangedAtMs.del(key)
    return -1.0
  tracker.lastRendered[key] = displaySignature
  -1.0

proc observeChipValue*(tracker: var FlowValueChangeTracker;
                       filePath: string; line: int; name: string;
                       displaySignature: string;
                       nowMs: float = -1.0): bool =
  ## Record `displaySignature` for `(filePath, line, name)` and return `true`
  ## iff a flash should be active (`observeChipValueElapsed(...) >= 0.0`).
  tracker.observeChipValueElapsed(filePath, line, name, displaySignature, nowMs) >= 0.0
