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
  InboxPress* = enum
    ipMissed   ## on nothing of the panel's
    ipTaken    ## a control of the panel (a toggle, a menu)
    ipOpened   ## a row: its session was asked for, and the popover closes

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
    tabPress*: proc(id: string; row, col: int): bool {.closure.}
      ## CTF-M13: a press at (`row`, `col`) of session `id`'s last drawn
      ## tab body (what `activity` drew): the control there runs (a held
      ## card's or the composer's button, a field takes the focus); false
      ## when no control is there.
    activityScope*: proc(id: string): string {.closure.}
      ## The pane scope session `id`'s tab gives the keys while none of its
      ## fields has them: its activity's, or its Changes panel's while the
      ## tab shows that (nil: the activity's).
    activityOperation*: proc(id, operation: string): bool {.closure.}
      ## Runs `operation` (a key resolved in the `activityScope`) on the
      ## part session `id`'s tab shows, or shows the other; false when it is
      ## neither's.
    activityScroll*: proc(id: string; delta: int) {.closure.}
      ## Scrolls the part session `id`'s tab shows by `delta` lines (negative: up).
    step*: proc(next: bool): string {.closure.}
      ## CTF-M7: Next (or Previous) on the operator's inbox, and the tab of
      ## the item's session opened and shown; "" when it stepped, else why
      ## not.
    canStep*: proc(next: bool): bool {.closure.}
      ## The inbox can step that way: it holds an item.
    inboxPanel*: proc(width, height: int): StyledGrid {.closure.}
      ## CTF-M7 4b: the inbox popover's drawing, `width` × `height` cells:
      ## CTF-P3's Inbox panel with no Previous / Next band of its own (the
      ## bar's group is the only one), as the host draws it.
    inboxPress*: proc(row, col: int): InboxPress {.closure.}
      ## A press at (`row`, `col`) of the last drawing.
    fieldPath*: proc(id: string): tuple[scope, input: string] {.closure.}
      ## CTF-M13: where session `id`'s focused field sits on the focus path:
      ## the pane scope that holds it and its input name (the composer's,
      ## or its held card's answer field on the inbox page's scope). Both
      ## are "" when its activity has the focus. The host names them, so
      ## this layer reaches no viewmodel internal past the facade.
    fieldText*: proc(id, text: string): bool {.closure.}
      ## Types `text` (a character, or a paste's first line) into session
      ## `id`'s focused field; false when none has the focus.
    fieldOperation*: proc(id, operation: string): bool {.closure.}
      ## Runs `operation` on session `id`'s fields: the activity's
      ## `session-composer.focus`, or, while a field has the focus, an
      ## `input.*` operation (Enter sends, the cancel key leaves); false when
      ## it is not theirs.

func installed*(h: AgentHarborHooks): bool = not h.menu.isNil
