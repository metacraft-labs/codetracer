## headless_app/agent_harbor_activity_input.nim -- how the keys and presses
## reach an opened Agent Harbor session's activity, for every host.
##
## The rule is the terminal's (`tui/app/runtime`, CTF-M3): while a session's
## tab is shown, its activity takes the keys. A key resolves in the
## `sessionActivity` scope (`activityScopePath`), so the activity's own key
## table (`overlay_rows`' `pane:sessionActivity`) answers first and the
## window's tables after it; an operation the timeline runs is run on it
## (`runActivityKey`), and any other is left to the window, which runs it as
## it runs every key. A press on one of the timeline's elements is the same:
## resolved in that scope, a user's row first, else the operation the
## element carries, and run on its target (`runActivityPressOf`); a host
## whose elements report their own presses resolves them here
## (`pressActivityElement`, the GPUI window).
##
## Each host says where the scope is in its own terms: the terminal and the
## GPUI window put it in their scope path while a session's tab is shown; the
## desktop window stamps it on the activity's element
## (`ActivityKeyScopeAttributes`), which its one key listener reads off the
## focus chain.
##
## Pure: native and JavaScript.

import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ../viewmodel/keymap/[editing_keymap, scope_path]
import ../viewmodel/input/element_press
import ../viewmodel/views/agent_harbor_activity_words

export scope_path

const
  ActivityKeyScopeAttributes*: array[2, tuple[name, value: string]] = [
    (ScopeKindAttribute, $ekPane), (ScopeIdAttribute, SessionActivityScope)]
    ## What an element holding the activity carries, so the focus inside it
    ## is the `sessionActivity` scope (a pane, by its kind).

proc stampActivityKeyScope*[R, N](r: R; host: N) =
  ## Makes `host`, the element holding the activity, the `sessionActivity`
  ## scope of the focus inside it (`ActivityKeyScopeAttributes`).
  mixin setAttribute
  for a in ActivityKeyScopeAttributes:
    r.setAttribute(host, a.name, a.value)

proc activityScopePath*(): ScopePath =
  ## Where an opened session's activity's keys resolve: the window, then the
  ## activity's pane.
  @[element(ekWindow, "window"), pane(SessionActivityScope)]

proc runActivityKey*(timeline: SessionTimelineVM;
                     res: EditingResolution): bool =
  ## Runs a key's resolution on `timeline` when it is one of the timeline's
  ## operations; false otherwise (and with no timeline), and the window runs
  ## it.
  res.kind == erOperation and not timeline.isNil and
    timeline.runActivityOperation(res.operation)

proc runActivityPressOf*(timeline: SessionTimelineVM; operation, target: string;
                         copy: proc(text: string) = nil): bool =
  ## Runs the operation a press on the timeline resolved to, on `target`;
  ## false when it is not the timeline's, or with no timeline.
  not timeline.isNil and operation.len > 0 and
    timeline.runActivityPress(operation, target, copy)

proc pressActivityElement*(timeline: SessionTimelineVM; resolve: PressResolver;
                           operation, target: string;
                           copy: proc(text: string) = nil): string =
  ## A press on an element of the activity that carries `operation` on
  ## `target`: resolved in the activity's scope through `resolve` (the
  ## window's pointer rows: a user's row first, else the operation the
  ## element carries) and run on `timeline`. The operation run, "" when none
  ## was.
  if timeline.isNil: return ""
  let outcome = resolveElementPress(resolve, activityScopePath(),
                                    ButtonElementKind, operation, {}, "Click")
  if timeline.runActivityPressOf(outcome.operation, target, copy):
    outcome.operation
  else: ""
