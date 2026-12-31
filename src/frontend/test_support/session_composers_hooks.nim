## Test support for `tui/host/agent_harbor_session_composers`: what a suite
## reads of a composer set's private state (std/importutils).

import std/[importutils, tables]
import ../tui/host/agent_harbor_session_composers
import ../tui/agent_harbor/ah_tui_canvas

privateAccess(TuiSessionComposers)

proc drawnBodyOf*(s: TuiSessionComposers; sessionId: string): AhCanvas =
  ## Session `sessionId`'s last drawn tab body (an empty canvas before the
  ## first).
  if s.isNil: return
  s.drawn.getOrDefault(sessionId)
