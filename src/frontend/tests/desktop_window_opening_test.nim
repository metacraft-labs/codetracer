## desktop_window_opening_test.nim
##
## THE DESKTOP'S WINDOW IS FITTED TO THE DISPLAY ELECTRON OPENS IT ON
## (`index/window_opening`, `common/window_policy`, PLAT-69 C5).
##
## ## The defect this pins
##
## A configured window larger than the screen is to be clamped to the work
## area of the display it opens on. The desktop clamped it to the PRIMARY
## display's work area, whatever display Electron then opened it on: where
## the display at the origin of the screen is not the primary one (X11 lets
## either be anywhere), a window opening on a larger display was shrunk to the
## primary's. Fitting the window to another display (the pointer's) and giving
## it a position there does not fix that: on Linux and Windows the constructor
## clamps the window to the display it starts on before the position moves it,
## and the move keeps that size.
##
## ## What is asserted
##
## Each window is made through `openDesktopWindow` with a stand-in for
## Electron's `BrowserWindow` constructor that sizes and places a new window
## the way Electron does when it is given no position:
##
## * Linux and Windows: at the rectangle (0, 0, width, height), centred on
##   the display that rectangle overlaps most, with its size clamped to that
##   display's work area — and then grown back to its minimum size, as a
##   window's size constraints do;
## * macOS: centred on the primary display, its size not clamped.
##
## So what is checked is the window it made: its size and minimum, and that it
## lies in the work area of the display it is on. Also: the window is given no
## position and the pointer is never read; a work area that cannot be read; the
## user's `window:` entry read defensively; the log line; and that
## `index/window.createMainWindow` makes its window through
## `openDesktopWindow` and nothing else.
##
## ## The stand-ins
##
## Electron's `screen` is a plain object over a list of displays:
## `getDisplayMatching` answers the display a rectangle overlaps most (as
## Chromium's `Screen::GetDisplayMatching` does), `getPrimaryDisplay` the one
## marked primary, and `getCursorScreenPoint` / `getDisplayNearestPoint` a
## pointer on the last display, counting how often they are asked. This lane
## runs under node, without Electron.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node).

import std/[unittest, jsffi, strutils]
import ../../common/window_policy
import ../index/window_opening

type Rect = tuple[x, y, width, height: int]

proc rect(r: Rect): JsObject =
  result = newJsObject()
  result["x"] = r.x
  result["y"] = r.y
  result["width"] = r.width
  result["height"] = r.height

proc rectOf(o: JsObject): Rect =
  (x: o["x"].to(int), y: o["y"].to(int),
   width: o["width"].to(int), height: o["height"].to(int))

proc display(bounds: Rect; panel = 0): JsObject =
  ## An Electron `Display` stand-in: its bounds, and a work area that is the
  ## bounds less a panel along the top edge.
  result = newJsObject()
  result["bounds"] = rect(bounds)
  result["workArea"] = rect((x: bounds.x, y: bounds.y + panel,
                             width: bounds.width,
                             height: bounds.height - panel))

proc overlap(a, b: Rect): int =
  let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
  let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
  if w > 0 and h > 0: w * h else: 0

proc inside(inner, outer: Rect): bool =
  inner.x >= outer.x and inner.y >= outer.y and
    inner.x + inner.width <= outer.x + outer.width and
    inner.y + inner.height <= outer.y + outer.height

var pointerReads = 0
  ## How often a stand-in screen was asked where the pointer is.

proc standInScreen(displays: seq[JsObject]; primary = 0): JsObject =
  ## Electron's `screen` over `displays`, `displays[primary]` the primary
  ## display, with the pointer on the last display.
  result = newJsObject()
  result["getDisplayMatching"] = proc(r: JsObject): JsObject =
    result = displays[primary]
    var most = 0
    for d in displays:
      let o = overlap(rectOf(r), rectOf(d["bounds"]))
      if o > most:
        result = d
        most = o
  result["getPrimaryDisplay"] = proc(): JsObject = displays[primary]
  result["getCursorScreenPoint"] = proc(): JsObject =
    inc pointerReads
    let b = rectOf(displays[^1]["bounds"])
    result = newJsObject()
    result["x"] = b.x + 10
    result["y"] = b.y + 10
  result["getDisplayNearestPoint"] = proc(at: JsObject): JsObject =
    inc pointerReads
    displays[^1]

proc constructorOf(make: proc(options: JsObject): JsObject): JsObject {.
    importjs: "((make) => function (options) { return make(options); })(#)".}
  ## A function `new` can call, that answers what `make` makes. A Nim closure
  ## cannot be one itself: it is a function bound to its environment, which
  ## `new` replaces with the object it makes.

proc standInBrowserWindow(screen: JsObject; platform: string): JsObject =
  ## Electron's `BrowserWindow` constructor, as it sizes and places a new
  ## window over `screen` on `platform` (the header). The window it makes
  ## keeps the options it was made with, and answers `getBounds()`.
  proc construct(options: JsObject): JsObject =
    var w = options["width"].to(int)
    var h = options["height"].to(int)
    var x, y: int
    if platform == "darwin":
      let b = rectOf(screen.getPrimaryDisplay()["bounds"])
      x = b.x + (b.width - w) div 2
      y = b.y + (b.height - h) div 2
    else:
      let area = rectOf(screen.getDisplayMatching(
        rect((x: 0, y: 0, width: w, height: h)))["workArea"])
      w = min(w, area.width)
      h = min(h, area.height)
      x = area.x + (area.width - w) div 2
      y = area.y + (area.height - h) div 2
    if not options["minWidth"].isUndefined:
      w = max(w, options["minWidth"].to(int))
    if not options["minHeight"].isUndefined:
      h = max(h, options["minHeight"].to(int))
    # A position, when one is given, moves the window and keeps its size.
    if not options["x"].isUndefined: x = options["x"].to(int)
    if not options["y"].isUndefined: y = options["y"].to(int)
    let bounds = rect((x: x, y: y, width: w, height: h))
    result = newJsObject()
    result["options"] = options
    result["getBounds"] = proc(): JsObject = bounds
  constructorOf(construct)

proc openWith(policyScreen, electronScreen: JsObject; launch: WindowLaunch;
              platform = "linux"): DesktopWindow =
  ## `openDesktopWindow` as `createMainWindow` calls it — options holding a
  ## title and nothing about size — handed `policyScreen`, with the stand-in
  ## constructor placing the window over `electronScreen`.
  let options = newJsObject()
  options["title"] = cstring"CodeTracer"
  openDesktopWindow(standInBrowserWindow(electronScreen, platform),
                    policyScreen, options, launch, cstring(platform))

proc openOn(screen: JsObject; launch: WindowLaunch;
            platform = "linux"): DesktopWindow =
  openWith(screen, screen, launch, platform)

proc boundsOf(opened: DesktopWindow): Rect =
  (x: opened.bounds.x, y: opened.bounds.y,
   width: opened.bounds.width, height: opened.bounds.height)

proc workAreaRect(d: JsObject): Rect = rectOf(d["workArea"])

proc windowed(width, height: int): WindowLaunch =
  resolveWindowLaunch(WindowSetting(initial: iwsWindowed, width: width,
                                    height: height))

let
  configured = windowed(1900, 1400)
    ## A configured 1900x1400 window.
  # X11: the display at the origin is not the primary one.
  big = display((x: 0, y: 0, width: 2560, height: 1440))
  primaryRight = display((x: 2560, y: 0, width: 1280, height: 800), panel = 32)
  bigAtOrigin = standInScreen(@[big, primaryRight], primary = 1)
  # A laptop at the origin, primary, and a larger display right of it.
  laptop = display((x: 0, y: 0, width: 1280, height: 800), panel = 32)
  external = display((x: 1280, y: 0, width: 2560, height: 1440))
  laptopAndExternal = standInScreen(@[laptop, external])

suite "the desktop's window is fitted to the display Electron opens it on":

  test "the display at the origin is not the primary: fitted to the one it opens on":
    let opened = openOn(bigAtOrigin, configured)
    check opened.area == WorkArea(width: 2560, height: 1440)
    # The primary display's work area would have shrunk it to 1280x768.
    check (opened.launch.width, opened.launch.height) == (1900, 1400)
    check opened.boundsOf == (x: 330, y: 20, width: 1900, height: 1400)
    check opened.boundsOf.inside(big.workAreaRect)

  test "a display smaller than the configured size: fitted to its work area":
    let opened = openOn(laptopAndExternal, configured)
    check opened.area == WorkArea(width: 1280, height: 768)
    check (opened.launch.width, opened.launch.height) == (1280, 768)
    check (opened.launch.minWidth, opened.launch.minHeight) ==
      (MinWindowWidth, MinWindowHeight)
    # Below the panel, on the display it was fitted to.
    check opened.boundsOf == (x: 0, y: 32, width: 1280, height: 768)
    check opened.boundsOf.inside(laptop.workAreaRect)

  test "the window is given its fitted size and no position, and the pointer is never read":
    pointerReads = 0
    let opened = openOn(laptopAndExternal, configured)
    let options = opened.window["options"]
    check options["title"].to(cstring) == cstring"CodeTracer"
    check (options["width"].to(int), options["height"].to(int)) == (1280, 768)
    check (options["minWidth"].to(int), options["minHeight"].to(int)) ==
      (MinWindowWidth, MinWindowHeight)
    check options["x"].isUndefined
    check options["y"].isUndefined
    check pointerReads == 0

  test "a size clamped off a neighbouring display is fitted to the display it then opens on":
    # 2700x1100 overlaps the wide display most, whose work area clamps it to
    # 1600x1100; that overlaps the display at the origin most, which clamps
    # it to 1024x768. Fitted once, it would be asked for at 1600x1100 with
    # the 1050 px minimum: wider than the display Electron puts it on.
    let small = display((x: 0, y: 0, width: 1024, height: 768))
    let wide = display((x: 1024, y: 0, width: 1600, height: 1200))
    let opened = openOn(standInScreen(@[small, wide]), windowed(2700, 1100))
    check opened.area == WorkArea(width: 1024, height: 768)
    check (opened.launch.width, opened.launch.height) == (1024, 768)
    check (opened.launch.minWidth, opened.launch.minHeight) ==
      (1024, MinWindowHeight)
    check opened.boundsOf == (x: 0, y: 0, width: 1024, height: 768)
    check opened.boundsOf.inside(small.workAreaRect)

  test "a maximized window is made at the size it restores to":
    let opened = openOn(laptopAndExternal,
                        resolveWindowLaunch(DefaultWindowSetting))
    check opened.launch.maximized
    check (opened.launch.width, opened.launch.height) == (1280, 768)
    check opened.boundsOf == (x: 0, y: 32, width: 1280, height: 768)

  test "on macOS the window opens on the primary display, fitted to its work area":
    # 3000x1600 overlaps the external display most: on Linux and Windows the
    # window opens there, on macOS on the primary display.
    let builtIn = display((x: 0, y: 0, width: 1280, height: 800), panel = 25)
    let screen = standInScreen(@[builtIn, external])
    let onMac = openOn(screen, windowed(3000, 1600), platform = "darwin")
    check onMac.area == WorkArea(width: 1280, height: 775)
    check (onMac.launch.width, onMac.launch.height) == (1280, 775)
    check onMac.boundsOf.inside(rectOf(builtIn["bounds"]))
    let onLinux = openOn(screen, windowed(3000, 1600), platform = "linux")
    check onLinux.area == WorkArea(width: 2560, height: 1440)
    check (onLinux.launch.width, onLinux.launch.height) == (2560, 1440)
    check onLinux.boundsOf.inside(external.workAreaRect)

  test "a display whose work area cannot be read in full: the primary display's":
    # The display at the origin answers a work area with no usable height.
    let halfRead = display((x: 0, y: 0, width: 2560, height: 1440))
    halfRead["workArea"]["height"] = cstring"tall"
    let opened = openWith(standInScreen(@[halfRead, primaryRight], primary = 1),
                          bigAtOrigin, configured)
    check opened.area == WorkArea(width: 1280, height: 768)
    check (opened.launch.width, opened.launch.height) == (1280, 768)

  test "no work area can be read: the configured size, and no position":
    let blank = newJsObject()
    blank["getDisplayMatching"] = proc(r: JsObject): JsObject = jsUndefined
    blank["getPrimaryDisplay"] = proc(): JsObject = jsNull
    let throwing = newJsObject()
    throwing["getDisplayMatching"] = proc(r: JsObject): JsObject =
      raise newException(ValueError, "no display")
    throwing["getPrimaryDisplay"] = proc(): JsObject =
      raise newException(ValueError, "no display")
    for screen in [jsUndefined, newJsObject(), blank, throwing]:
      let opened = openWith(screen, laptopAndExternal, configured)
      check opened.area == WorkArea()
      check opened.launch == configured
      let options = opened.window["options"]
      check (options["width"].to(int), options["height"].to(int)) ==
        (1900, 1400)
      check options["x"].isUndefined
      check options["y"].isUndefined

  test "a display's work area is read defensively":
    # Each value makes the only display's work area unreadable, so nothing
    # is known and nothing is clamped.
    for odd in [toJs(cstring"wide"), toJs(cstring"1280"), toJs(true),
                toJs(NaN), toJs(Inf), toJs(-Inf), toJs(1279.6), jsNull,
                jsUndefined]:
      let d = display((x: 0, y: 0, width: 1280, height: 800))
      d["workArea"]["width"] = odd
      let opened = openWith(standInScreen(@[d]), laptopAndExternal, configured)
      check opened.area == WorkArea()
      check opened.launch == configured
    let noArea = display((x: 0, y: 0, width: 1280, height: 800))
    noArea["workArea"] = jsUndefined
    check openWith(standInScreen(@[noArea]), laptopAndExternal,
                   configured).area == WorkArea()

  test "the log line names the state first, then the window and the work area":
    check describeOpening(openOn(laptopAndExternal, windowed(1200, 700))) ==
      "windowed 1200x700 at 40,66, fitted to a 1280x768 work area"
    let maximized = describeOpening(openOn(laptopAndExternal,
      resolveWindowLaunch(DefaultWindowSetting)))
    check maximized == "maximized, restoring to 1280x768 at 0,32, " &
                       "fitted to a 1280x768 work area"
    check describeOpening(openWith(jsUndefined, laptopAndExternal,
                                   configured)).endsWith(
      "(the work area could not be read)")

  test "a window that reports no usable bounds is logged at the size it was made":
    proc unplaced(options: JsObject): JsObject =
      result = newJsObject()
      result["getBounds"] = proc(): JsObject =
        result = rect((x: 0, y: 32, width: 1280, height: 768))
        result["x"] = toJs(NaN)
    let opened = openDesktopWindow(constructorOf(unplaced), laptopAndExternal,
                                   newJsObject(), configured, cstring"linux")
    check opened.boundsOf == (x: 0, y: 0, width: 0, height: 0)
    check describeOpening(opened) ==
      "windowed 1280x768 (as made; the window reported no bounds), " &
      "fitted to a 1280x768 work area"

suite "the desktop reads the user's window entry defensively":

  proc entry(fields: openArray[(string, JsObject)]): JsObject =
    result = newJsObject()
    for (key, value) in fields:
      result[cstring(key)] = value

  test "no entry: maximized, restoring to 1900x1400, as before the entry existed":
    for none in [jsUndefined, jsNull]:
      let read = windowLaunchOfEntry(none)
      check read.problems.len == 0
      check read.launch == resolveWindowLaunch(DefaultWindowSetting)

  test "a windowed entry with a size":
    let read = windowLaunchOfEntry(entry({"initial": toJs(cstring"windowed"),
      "width": toJs(1200), "height": toJs(700)}))
    check read.problems.len == 0
    check read.launch == windowed(1200, 700)

  test "a size that cannot be one is reported, and the default used":
    # js-yaml reads `.nan`, `.inf` and `-.inf` as these numbers.
    for (odd, shown) in [(toJs(NaN), "nan"), (toJs(Inf), "inf"),
                         (toJs(-Inf), "-inf"), (toJs(1900.5), "1900.5"),
                         (toJs(1e9), "1000000000.0"), (toJs(0), "0")]:
      checkpoint shown
      let read = windowLaunchOfEntry(entry({"width": odd}))
      check read.problems == @["window.width: " & shown &
                               " is not a window size"]
      check read.launch.width == DefaultWindowWidth
    let text = windowLaunchOfEntry(entry({"height": toJs(cstring"tall")}))
    check text.problems == @["window.height is not a number"]
    check text.launch.height == DefaultWindowHeight

  test "a whole size beyond any display is the policy's to report":
    let huge = windowLaunchOfEntry(entry({"width": toJs(40000)}))
    check huge.problems == @["window.width: 40000 is not a window size; " &
                             "using " & $DefaultWindowWidth]
    check huge.launch.width == DefaultWindowWidth

  test "a wrong state type and a size below the minimum are reported":
    let state = windowLaunchOfEntry(entry({"initial": toJs(5)}))
    check state.problems == @["window.initial is not a string"]
    check state.launch.maximized
    let small = windowLaunchOfEntry(entry({"width": toJs(500)}))
    check small.launch.width == MinWindowWidth
    check small.problems.len == 1

suite "createMainWindow opens its window through openDesktopWindow alone":
  # `createMainWindow`'s body is compiled into `index.js` only (it is under
  # `when not defined(server)`, and this lane builds with `-d:server`), so
  # its source is what is held here: it hands the window's geometry to
  # `openDesktopWindow`, tested above, and decides none of it itself.
  const WindowSource = staticRead("../index/window.nim")

  test "the window is made by openDesktopWindow, and sized and placed nowhere else":
    let start = WindowSource.find("proc createMainWindow*")
    check start >= 0
    let stop = WindowSource.find("\nproc ", start + 1)
    let body = WindowSource[start ..< (if stop < 0: WindowSource.len else: stop)]
    check body.count("openDesktopWindow(") == 1
    # With Electron's own constructor, `screen` and platform, and the
    # configured launch: the call this suite drives with stand-ins.
    check ("openDesktopWindow(electron.BrowserWindow,electron.screen," &
           "initInfo,windowLaunchOf(config),nodeProcess.platform)") in
          body.splitWhitespace.join("")
    for decided in ["jsnew", "getPrimaryDisplay", "getDisplay",
                    "getCursorScreenPoint", "workArea", "setBounds", "setSize",
                    "setPosition", "\"width\"", "minWidth", "minHeight",
                    "initInfo[\"x\"]", "initInfo[\"y\"]"]:
      checkpoint decided
      check decided notin body
