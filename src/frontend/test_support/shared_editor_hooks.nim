## Test support for `ui/shared_editor`: what a suite reads of an editor's
## private state (std/importutils).

import std/importutils
import ../ui/shared_editor

privateAccess(SharedEditor)

proc tokenizerFrontier*(ed: SharedEditor): int =
  ## The lines the tokenizer's cache holds, for a suite to read.
  ed.contextsValid
