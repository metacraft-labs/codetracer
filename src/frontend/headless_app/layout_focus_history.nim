## headless_app/layout_focus_history.nim — which panes had focus, most recent
## first, per window.
##
## The docking-layout core has no focus: a layout is an arrangement, and
## "which pane was focused before this one" is session state with no place in
## a saved layout. Two gestures need it, and this ViewModel keeps it for every
## front end:
##
##   * `layout.focus-last` (back and forth) — the previously focused pane;
##   * directional focus's tie-break — when two panes tie on the facing edge,
##     the more recently focused one wins (i3 and sway enter a container at
##     its previously focused child). `preferredOf` is the `preferred`
##     argument `layout_gestures.neighbourOf` and `edgeQuery` take.
##
## A value: a front end keeps one beside its layout, reports every focus
## change (`noteFocus`) and prunes it after every applied command that may
## have removed a pane (`prune`). Pure; no clock.

import std/[options, tables]

import ct_docking_layout/layout_model

type
  FocusHistory* = object
    byWindow*: Table[int, seq[PaneId]]
      ## Per window (`window_set.WindowId`'s number), the panes that had
      ## focus, most recent first, each once.

  FocusHistoryLimit* = range[1 .. 1000]

const DefaultFocusHistoryLimit*: FocusHistoryLimit = 32
  ## How many panes a window remembers. More than any layout holds in
  ## practice; the bound only keeps a long session's history finite.

func initFocusHistory*(): FocusHistory =
  FocusHistory(byWindow: initTable[int, seq[PaneId]]())

func noteFocus*(h: var FocusHistory; window: int; pane: PaneId;
                limit: FocusHistoryLimit = DefaultFocusHistoryLimit) =
  ## `pane` took focus in `window`: it becomes the most recent.
  var list = h.byWindow.getOrDefault(window)
  let at = list.find(pane)
  if at == 0:
    return
  if at > 0:
    list.delete(at)
  list.insert(pane, 0)
  if list.len > int(limit):
    list.setLen(int(limit))
  h.byWindow[window] = list

func prune*(h: var FocusHistory; window: int; layout: Layout) =
  ## Forget the panes `layout` no longer places or docks (a command removed
  ## them, or moved them to another window).
  if window notin h.byWindow:
    return
  var kept: seq[PaneId] = @[]
  for p in h.byWindow[window]:
    if layout.tree.contains(p) or layout.dockedIndex(p) >= 0:
      kept.add p
  h.byWindow[window] = kept

func preferredOf*(h: FocusHistory; window: int): seq[PaneId] =
  ## The window's panes, most recently focused first: directional focus's
  ## tie-break.
  h.byWindow.getOrDefault(window)

func focusLast*(h: FocusHistory; window: int): Option[PaneId] =
  ## `layout.focus-last`: the pane focused before the current one, or `none`.
  let list = h.byWindow.getOrDefault(window)
  if list.len >= 2: some(list[1]) else: none(PaneId)
