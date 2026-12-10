## desktop_window_work_area_test.nim
##
## THE DESKTOP FITS ITS WINDOW TO THE DISPLAY THE WINDOW OPENS ON — not to the
## primary display (`index/window_work_area`, `common/window_policy`).
##
## ## The defect this pins
##
## A configured window larger than the screen is clamped to the work area of
## the display it opens on. The desktop clamped it to the PRIMARY display's
## work area (`screen.getPrimaryDisplay().workAreaSize`) whatever display the
## window opened on: on a second, smaller display the window kept a size that
## display cannot show, and on a larger one it was shrunk to the primary's.
##
## ## What is asserted
##
## * With the pointer on the second display, the work area is the second
##   display's, not the primary's; a configured window is fitted to it and
##   centred in it, so it opens on that display at a size that display shows.
## * With the pointer on the primary display, a window larger than it is
##   fitted to the primary's work area — panel excluded — and placed inside it.
## * The pointer cannot be read: the primary display's work area.
## * No display can be read: the work area is not known, and a configured
##   window keeps its size.
## * A display's work area is read defensively: a missing one, or a field
##   that is not a finite number, is "not read".
##
## ## The stand-in
##
## Electron's `screen` is a plain object with the three methods the module
## calls, over two displays side by side; its `getDisplayNearestPoint` answers
## the display holding the point. This lane runs under node, without Electron.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node).

import std/[unittest, jsffi]
import ../../common/window_policy
import ../index/window_work_area

proc rect(x, y, width, height: int): JsObject =
  result = newJsObject()
  result["x"] = x
  result["y"] = y
  result["width"] = width
  result["height"] = height

proc display(x, y, width, height, topPanel: int): JsObject =
  ## An Electron `Display` stand-in: its bounds, and a work area that is the
  ## bounds less a panel along the top edge.
  result = newJsObject()
  result["bounds"] = rect(x, y, width, height)
  result["workArea"] = rect(x, y + topPanel, width, height - topPanel)

proc point(x, y: int): JsObject =
  result = newJsObject()
  result["x"] = x
  result["y"] = y

proc holds(display, at: JsObject): bool =
  let b = display["bounds"]
  let (x, y) = (at["x"].to(int), at["y"].to(int))
  x >= b["x"].to(int) and x < b["x"].to(int) + b["width"].to(int) and
    y >= b["y"].to(int) and y < b["y"].to(int) + b["height"].to(int)

proc standInScreen(displays: seq[JsObject]; pointer: JsObject;
                   pointerReadable = true): JsObject =
  ## Electron's `screen` over `displays`, the first of them primary, with the
  ## pointer at `pointer` — or, when it is not `pointerReadable`, a
  ## `getCursorScreenPoint` that throws.
  result = newJsObject()
  result["getCursorScreenPoint"] = proc(): JsObject =
    if not pointerReadable:
      raise newException(ValueError, "the pointer cannot be read")
    pointer
  result["getDisplayNearestPoint"] = proc(at: JsObject): JsObject =
    for d in displays:
      if d.holds(at):
        return d
    displays[0]
  result["getPrimaryDisplay"] = proc(): JsObject = displays[0]

let
  primary = display(0, 0, 1280, 800, topPanel = 32)
    ## 1280x800 at the origin, under a 32 px panel.
  second = display(1280, 0, 2560, 1440, topPanel = 0)
    ## 2560x1440, right of the primary display, with no panel.
  configured = resolveWindowLaunch(
    WindowSetting(initial: iwsWindowed, width: 1900, height: 1400))
    ## A configured 1900x1400 window: larger than the primary display, and
    ## smaller than the second one.

suite "the desktop's window is fitted to the display it opens on":

  test "the pointer on the second display: its work area, not the primary's":
    let area = openingWorkArea(standInScreen(@[primary, second],
                                             point(2000, 700)))
    check area == WorkArea(x: 1280, y: 0, width: 2560, height: 1440)
    # The primary display's work area would have shrunk it to 1280x768.
    let launch = clampLaunchToWorkArea(configured, area)
    check (launch.width, launch.height) == (1900, 1400)
    let corner = centredIn(launch.width, launch.height, area)
    check corner == (x: 1610, y: 20)
    # The whole window lies on the second display.
    check second.holds(point(corner.x, corner.y))
    check second.holds(point(corner.x + launch.width - 1,
                             corner.y + launch.height - 1))

  test "the pointer on the primary display: fitted to its work area":
    let area = openingWorkArea(standInScreen(@[primary, second],
                                             point(100, 100)))
    check area == WorkArea(x: 0, y: 32, width: 1280, height: 768)
    let launch = clampLaunchToWorkArea(configured, area)
    check (launch.width, launch.height) == (1280, 768)
    check centredIn(launch.width, launch.height, area) == (x: 0, y: 32)

  test "the pointer cannot be read: the primary display's work area":
    let area = openingWorkArea(standInScreen(@[primary, second],
                                             point(2000, 700),
                                             pointerReadable = false))
    check area == WorkArea(x: 0, y: 32, width: 1280, height: 768)

  test "no display can be read: nothing is known, nothing is clamped":
    check openingWorkArea(jsUndefined) == WorkArea()
    check openingWorkArea(newJsObject()) == WorkArea()
    let blank = newJsObject()
    blank["getCursorScreenPoint"] = proc(): JsObject = point(5, 5)
    blank["getDisplayNearestPoint"] = proc(at: JsObject): JsObject =
      jsUndefined
    blank["getPrimaryDisplay"] = proc(): JsObject = jsNull
    let area = openingWorkArea(blank)
    check area == WorkArea()
    check not workAreaKnown(area)
    check clampLaunchToWorkArea(configured, area) == configured

  test "a display's work area is read defensively":
    check workAreaOfDisplay(jsUndefined) == WorkArea()
    check workAreaOfDisplay(newJsObject()) == WorkArea()
    let odd = display(0, 0, 1280, 800, topPanel = 0)
    odd["workArea"]["width"] = cstring"wide"
    odd["workArea"]["height"] = Inf
    check workAreaOfDisplay(odd) == WorkArea(x: 0, y: 0, width: 0, height: 0)
    let fractional = display(0, 0, 1280, 800, topPanel = 0)
    fractional["workArea"]["width"] = 1279.6
    check workAreaOfDisplay(fractional).width == 1280
