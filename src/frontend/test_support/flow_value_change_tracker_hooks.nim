## Test support over `ui/flow_value_change_tracker`.

import ../ui/flow_value_change_tracker

proc observeChipValue*(tracker: var FlowValueChangeTracker;
                       filePath: string; line: int; name: string;
                       displaySignature: string;
                       nowMs: float = -1.0): bool =
  ## Record `displaySignature` for `(filePath, line, name)` and return `true`
  ## iff a flash should be active (`observeChipValueElapsed(...) >= 0.0`).
  tracker.observeChipValueElapsed(filePath, line, name, displaySignature, nowMs) >= 0.0
