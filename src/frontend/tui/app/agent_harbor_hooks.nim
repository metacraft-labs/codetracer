## tui/app/agent_harbor_hooks.nim -- what the app layer asks of the host's
## Agent Harbor source.
##
## The terminal's Agent Harbor sessions live in the host
## (`tui/host/agent_harbor_source.nim`: the server, its live data source, the
## session strip). The app layer cannot import the host, so the host installs
## these hooks on the app (`TuiApp.agentHarbor`) and publishes the top bar's
## item text (`TuiApp.agentHarborItem`) on every tick. With no Agent Harbor
## server the hooks stay nil and the app draws nothing of Agent Harbor.

import ../../headless_app/pane_clicks
import ./views/[agent_session_view, styled_row]

type
  AgentHarborHooks* = object
    menu*: proc(): ContextMenuModel {.closure.}
      ## The session list, as the menu the top bar's item opens.
    open*: proc(id: string): string {.closure.}
      ## Opens listed session `id` as a tab and shows it; "" when it did,
      ## else why not.
    close*: proc(id: string): bool {.closure.}
      ## Closes `id`'s tab; the session goes back to the list.
    view*: proc(id: string): AgentSessionView {.closure.}
      ## What session `id`'s tab shows.
    activity*: proc(id: string; width, height: int): StyledGrid {.closure.}
      ## Session `id`'s activity, drawn `width` x `height` cells, for its
      ## tab's body below the facts (nil: the host draws none).
    activityOperation*: proc(id, operation: string): bool {.closure.}
      ## Runs `operation` (a key resolved in the `sessionActivity` scope)
      ## on session `id`'s activity; false when it is not the activity's.
    activityScroll*: proc(id: string; delta: int) {.closure.}
      ## Scrolls session `id`'s activity by `delta` lines (negative: up).
    step*: proc(next: bool): string {.closure.}
      ## CTF-M7: Next (or Previous) on the operator's inbox, and the tab of
      ## the item's session opened and shown; "" when it stepped, else why
      ## not.
    canStep*: proc(next: bool): bool {.closure.}
      ## The inbox can step that way: it holds an item.

func installed*(h: AgentHarborHooks): bool = not h.menu.isNil
