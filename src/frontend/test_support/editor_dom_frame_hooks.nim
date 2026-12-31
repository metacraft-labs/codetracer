## Test support for `view_vocabulary/editor_dom_frame`: what a suite reads
## of a line index's private state (std/importutils).

import std/importutils
import ../view_vocabulary/editor_dom_frame

privateAccess(LineIndex)

proc allStarts*(ix: LineIndex): seq[int] =
  ## Every line's start: the list a flat index holds, built from the store
  ## for one that has none (for a suite comparing two indexes).
  if not ix.hasStore:
    # `startAt`'s rule: the entries from `shiftFrom` on are stored `shiftBy` short.
    for i in 0 ..< ix.starts.len:
      result.add ix.starts[i] + (if i >= ix.shiftFrom: ix.shiftBy else: 0)
    return
  for l in 0 ..< ix.lineCount: result.add ix.lineStart(l)
