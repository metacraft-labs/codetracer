## zgui/app/zgui_editor_keys.nim — the zgui window's key path, opened to the
## features that layer over the editor (the in-document find first).
##
## The window resolves every key through the shared keymap router
## (`main.onWindowKey`). A feature that adds a keymap layer while it is open,
## reads the keys in its own field, or works a little per frame does so
## through these hooks instead of editing the window's key handler:
##
##   * `beforeRoute`: before each key is routed, the feature may push or pop
##     its layer on the router, append its scope elements to the path (the
##     path ends in the `ekEditor` element when the editor holds the keyboard;
##     `editorHasFocus` says the same), choose the navigation mode and amend
##     the facts the router's when-clauses read (the window has built them);
##   * `onResolved`: after the router answered and before the window
##     dispatches the answer; `true` consumes the key. A pending chord never
##     reaches it;
##   * `onFrame`: after `requestEditorTick`, on the window's next tick; a
##     feature that still has work asks again;
##   * `beforeDraw`: just before every draw of the editor's frame.
##
## What the host lends a feature: the editor's frame (`editorFrame`, nil while
## the window has none: its `model.doc` is the editor's document,
## `model.scrollTop` / `scrollLeft` its scroll, `model.height` its viewport
## height in px as last drawn, `revealLine` scrolls a line to the centre),
## and `requestEditorRedraw` to draw it again.
##
## Unset hooks change nothing: the window behaves as it did without them.

import ../../viewmodel/keymap/[keymap_router, editing_keymap, scope_path, context_keys]
import ./zgui_editor_frame

export keymap_router, editing_keymap, scope_path, context_keys,
  zgui_editor_frame

type
  ZguiEditorKeyHooks* = object
    beforeRoute*: proc(router: var KeymapRouter; path: var ScopePath;
                       navMode: var NavigationMode; facts: var SessionFacts)
    onResolved*: proc(res: EditingResolution; nowMs: int64): bool
    onFrame*: proc(nowMs: int64)
    beforeDraw*: proc(f: ZguiEditorFrame)

  ZguiEditorHost* = object
    ## What the window provides; set by the window when it is built.
    frame*: proc(): ZguiEditorFrame
    hasFocus*: proc(): bool
    redraw*: proc()
    tick*: proc()

var gEditorKeyHooks*: ZguiEditorKeyHooks
  ## The features' hooks; nil fields are skipped.
var gEditorHost*: ZguiEditorHost
  ## The window's side; nil fields answer as if there were no editor.

proc editorFrame*(): ZguiEditorFrame =
  ## The editor's frame, or nil while the window shows none.
  if gEditorHost.frame.isNil: nil else: gEditorHost.frame()

proc editorHasFocus*(): bool =
  ## Whether the editor holds the keyboard.
  not gEditorHost.hasFocus.isNil and gEditorHost.hasFocus()

proc requestEditorRedraw*() =
  ## Draw the editor's frame again.
  if not gEditorHost.redraw.isNil: gEditorHost.redraw()

proc requestEditorTick*() =
  ## Run `onFrame` on the window's next tick.
  if not gEditorHost.tick.isNil: gEditorHost.tick()

proc hookBeforeRoute*(router: var KeymapRouter; path: var ScopePath;
                      navMode: var NavigationMode; facts: var SessionFacts) =
  if not gEditorKeyHooks.beforeRoute.isNil:
    gEditorKeyHooks.beforeRoute(router, path, navMode, facts)

proc hookResolved*(res: EditingResolution; nowMs: int64): bool =
  ## Whether a feature consumed the resolved key.
  not gEditorKeyHooks.onResolved.isNil and gEditorKeyHooks.onResolved(res, nowMs)

proc hookFrame*(nowMs: int64) =
  if not gEditorKeyHooks.onFrame.isNil: gEditorKeyHooks.onFrame(nowMs)

proc hookBeforeDraw*(f: ZguiEditorFrame) =
  ## Just before the window draws the editor's frame, with its scroll and
  ## size for that draw already set (a feature sets its decorations for the
  ## lines about to be drawn).
  if not gEditorKeyHooks.beforeDraw.isNil: gEditorKeyHooks.beforeDraw(f)
