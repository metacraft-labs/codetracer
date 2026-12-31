## Test support over `viewmodel/editing_core`.

import ../viewmodel/editing_core

proc derivationsHeld*(d: EditingDocument): bool =
  ## Whether the core still keeps something derived from `d`'s document:
  ## what `releaseDocument` lets go of.
  memoHolds(d.state.docText)
