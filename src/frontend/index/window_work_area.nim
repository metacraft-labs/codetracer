## window_work_area.nim — WHICH DISPLAY THE DESKTOP'S WINDOW OPENS ON, and
## that display's work area: what `common/window_policy` fits a configured
## window to (`clampLaunchToWorkArea`, PLAT-69 C5).
##
## The window is fitted to the work area of the display it opens on — not to
## the primary display's, which on a host with several displays need not be
## that display: a window opening on a smaller second display would keep a
## size it cannot show, and one opening on a larger display would be shrunk
## to the primary's. So the display is decided HERE, once, and
## `index/window.createMainWindow` both fits the window to that display's
## work area and asks for the window there, centred in it
## (`window_policy.centredIn`): the display the window was fitted to and the
## display it opens on are the same one.
##
## The display is the one under the pointer: the display the user is working
## on, and the one a window manager that places new windows itself puts a new
## window on. When the pointer cannot be read it is the primary display;
## when no display can be read the work area is not known, and the window is
## neither clamped nor placed. Under Wayland a client can neither read the
## pointer before it has a window nor place its window: Electron then answers
## a point at the origin of its screen, and the compositor picks the display.
##
## Read from Electron's `screen` module
## (https://www.electronjs.org/docs/latest/api/screen):
## `getCursorScreenPoint`, `getDisplayNearestPoint`, `getPrimaryDisplay`, and
## a display's `workArea` rectangle
## (https://www.electronjs.org/docs/latest/api/structures/display), in DIP —
## the logical pixels a `BrowserWindow`'s size and position are given in.
## `screen` is a parameter, so the main-process suite drives this module with
## a stand-in (`frontend/tests/desktop_window_work_area_test.nim`).

import std/[jsffi, math]
import ../../common/window_policy

const ScreenCoordinateLimit = 1_000_000.0
  ## Far beyond any arrangement of displays; a coordinate past it is not one.

proc absent(value: JsObject): bool =
  value.isNil or value.isUndefined or value.isNull

proc workAreaOfDisplay*(display: JsObject): WorkArea =
  ## `display.workArea` as the policy's `WorkArea`. Read defensively, as
  ## everything Electron hands over is untyped here: no display, no
  ## `workArea`, or a field that is not a finite number reads as 0 — "not
  ## read" for an extent, which then clamps nothing.
  if display.absent:
    return
  let area = display[cstring"workArea"]
  if area.absent:
    return
  proc coordinate(key: cstring): int =
    let value = area[key]
    if jsTypeOf(value) != cstring"number":
      return 0
    let f = value.to(float)
    if f.isNaN or abs(f) > ScreenCoordinateLimit:
      return 0
    int(round(f))
  WorkArea(x: coordinate("x"), y: coordinate("y"),
           width: coordinate("width"), height: coordinate("height"))

proc openingWorkArea*(screen: JsObject): WorkArea =
  ## The work area of the display a new window opens on: the display under
  ## the pointer, else the primary display, else not known (all 0) — the
  ## module's header says why. Never raises: a `screen` that throws, or
  ## answers nothing usable, is a display that could not be read.
  if screen.absent:
    return
  try:
    result = workAreaOfDisplay(
      screen.getDisplayNearestPoint(screen.getCursorScreenPoint()))
  except:
    result = WorkArea()
  if not workAreaKnown(result):
    try:
      result = workAreaOfDisplay(screen.getPrimaryDisplay())
    except:
      result = WorkArea()
