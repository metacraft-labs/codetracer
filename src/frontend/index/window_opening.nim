## window_opening.nim — HOW THE DESKTOP OPENS A WINDOW (PLAT-69 C5): at the
## size and in the state the user configured (`windowLaunchOfEntry`, from the
## `window:` entry), fitted to the work area of the display it opens on
## (`common/window_policy.clampLaunchToWorkArea`). `openDesktopWindow` makes
## the `BrowserWindow`; `index/window.createMainWindow`, which the first
## window and every window opened for a session come from, decides nothing
## about the window's size or display itself. (The install dialog,
## `index/install`, is a fixed-size modal of its own.)
##
## ## The display a window opens on
##
## It is the display ELECTRON puts a new window on — this module gives the
## window no position, so that stays so. Given none, a new `BrowserWindow`
##
## * on Linux and Windows starts at the rectangle (0, 0, width, height) and
##   is centred on the display that rectangle overlaps most — the display
##   `screen.getDisplayMatching` answers for it — with its size clamped to
##   that display's work area (Chromium's `CenterWindow`, called by the
##   constructor of Electron's `NativeWindowViews`);
## * on macOS is centred on the primary display (the first `NSScreen`, in
##   Electron's `NativeWindowMac`), and its size is not clamped at all.
##
## So the policy is handed the work area of that display: the display matching
## (0, 0, width, height), or on macOS the primary display. A clamped size can
## overlap another display most (it reaches less far onto a neighbour), so the
## display is matched again for the clamped size, until the size stays
## (`fitToOpeningDisplay`): the window then opens on the display whose work
## area it fits. Usually that is the display at the origin of the screen (on
## Windows and macOS, the primary display): where the desktop's window opened
## before it was fitted, and like the GPUI front-end, which centres its window
## on the primary display.
##
## Not covered: a window manager or compositor that moves the new window to
## another display. A Wayland compositor always picks the output itself, and
## Electron cannot read the pointer there; the window keeps the size it was
## fitted to.
##
## Electron's `screen` (https://www.electronjs.org/docs/latest/api/screen) and
## `Display` (https://www.electronjs.org/docs/latest/api/structures/display)
## are in DIP, the logical pixels a `BrowserWindow`'s size is given in. The
## constructor, `screen` and the platform are parameters, so the main-process
## suite drives this module with stand-ins
## (`frontend/tests/desktop_window_opening_test.nim`).

import std/[jsffi, math]
import ../lib/jslib
import ../../common/window_policy

const
  JsNumberLimit = 1_000_000.0
    ## Beyond any window size, work area or position on any arrangement of
    ## displays: a number past it is none of those.
  MaxFittingRounds = 8
    ## A guard, not a tuning. Each round of `fitToOpeningDisplay` that does
    ## not settle shrinks the size to an extent of a display's work area, so
    ## it settles within a round or two per display; the guard only stops a
    ## `screen` whose answers never settle from looping.

type
  DesktopWindow* = object
    ## A window `openDesktopWindow` made, and what it was made with.
    window*: JsObject
      ## The `BrowserWindow`.
    launch*: WindowLaunch
      ## The launch it was made with: the configured one, fitted to `area`.
      ## Maximizing it (`maximized`) is the caller's to do, once it has
      ## hooked the window's events.
    area*: WorkArea
      ## The work area it was fitted to; zero when none could be read, and
      ## the window then has the configured size.
    bounds*: tuple[x, y, width, height: int]
      ## Where the window is, and its size, as it reports them once made
      ## (`getBounds()`); zero when it reports nothing usable.

proc wholeNumber(value: JsObject): tuple[read: bool, value: int] =
  ## `value` when it is a whole JavaScript number within ±`JsNumberLimit`;
  ## not read when it is anything else — not a number, a fraction, `NaN` or
  ## ±Infinity. Everything js-yaml and Electron hand over is untyped here.
  ## (`f != trunc(f)` holds for a fraction and for NaN; `abs(f) >
  ## JsNumberLimit` for ±Infinity.)
  if jsTypeOf(value) != cstring"number":
    return
  let f = value.to(float)
  if abs(f) > JsNumberLimit or f != trunc(f):
    return
  (read: true, value: int(f))

proc windowLaunchOfEntry*(entry: JsObject):
    tuple[launch: WindowLaunch, problems: seq[string]] =
  ## How the window opens, from the user's `window:` entry as js-yaml hands
  ## it over — the policy the GPUI front-end applies too
  ## (`common/window_policy`). The entry is UNTYPED: a field is taken only
  ## when it is of the type the setting needs (`initial` a string, `width` and
  ## `height` whole numbers, as the GPUI front-end reads them), and anything
  ## else counts as "not given" and is a problem to report. A config file
  ## from before the entry existed has none, and opens maximized as the
  ## desktop always did.
  var initial = ""
  var width, height = 0
  var problems: seq[string]
  if not entry.isNone:
    let state = entry[cstring"initial"]
    if jsTypeOf(state) == cstring"string":
      initial = $state.to(cstring)
    elif not state.isUndefined:
      problems.add "window.initial is not a string"
    proc extent(key: string; problems: var seq[string]): int =
      ## The entry's `key` when it is a whole number (`wholeNumber`), which
      ## the policy then checks; otherwise 0, "not given", and a problem
      ## when the entry has a `key` that cannot be a size at all (a fraction,
      ## NaN or ±Infinity — js-yaml reads `.nan` and `.inf` — or 0).
      let value = entry[cstring(key)]
      if value.isUndefined:
        return 0
      if jsTypeOf(value) != cstring"number":
        problems.add "window." & key & " is not a number"
        return 0
      let n = wholeNumber(value)
      if not n.read or n.value == 0:
        problems.add "window." & key & ": " &
                     (if n.read: "0" else: $value.to(float)) &
                     " is not a window size"
        return 0
      n.value
    width = extent("width", problems)
    height = extent("height", problems)
  let parsed = parseWindowSetting(initial, width, height)
  (launch: resolveWindowLaunch(parsed.setting),
   problems: problems & parsed.problems)

proc workAreaOfDisplay(display: JsObject): WorkArea =
  ## The size of `display.workArea`. An extent that is missing, or is not a
  ## whole number, is 0: not read, which clamps nothing.
  if display.isNone:
    return
  let area = display[cstring"workArea"]
  if area.isNone:
    return
  WorkArea(width: wholeNumber(area[cstring"width"]).value,
           height: wholeNumber(area[cstring"height"]).value)

proc creationRectangle(width, height: int): JsObject =
  ## The rectangle a new window of this size starts at on Linux and Windows:
  ## at the origin of the screen.
  result = newJsObject()
  result["x"] = 0
  result["y"] = 0
  result["width"] = width
  result["height"] = height

proc openingWorkArea(screen: JsObject; width, height: int;
                     platform: cstring): WorkArea =
  ## The work area of the display a new window of this size opens on (the
  ## module's header); the primary display's when that one cannot be read in
  ## full; not known when neither can. Never raises: a `screen` that throws,
  ## or answers nothing usable, is a display that could not be read.
  try:
    result = workAreaOfDisplay(
      if platform == cstring"darwin": screen.getPrimaryDisplay()
      else: screen.getDisplayMatching(creationRectangle(width, height)))
  except:
    result = WorkArea()
  if not workAreaKnown(result):
    try:
      result = workAreaOfDisplay(screen.getPrimaryDisplay())
    except:
      result = WorkArea()

proc fitToOpeningDisplay(screen: JsObject; launch: WindowLaunch;
                         platform: cstring):
    tuple[launch: WindowLaunch, area: WorkArea] =
  ## `launch` fitted to the work area of the display a window of its size
  ## opens on, and that work area; the launch as it is, and the work area
  ## zero, when no work area can be read. The display is matched again for
  ## each clamped size until the size stays: the window then opens on the
  ## display whose work area it fits.
  result = (launch: launch, area: WorkArea())
  if screen.isNone:
    return
  for _ in 1 .. MaxFittingRounds:
    let area = openingWorkArea(screen, result.launch.width,
                               result.launch.height, platform)
    if not workAreaKnown(area):
      return
    let fitted = clampLaunchToWorkArea(result.launch, area)
    result.area = area
    if fitted == result.launch:
      return
    result.launch = fitted

proc boundsOf(window: JsObject): tuple[x, y, width, height: int] =
  ## The window's `getBounds()`, read defensively: all zero unless all four
  ## of its fields are whole numbers.
  try:
    let b = window.getBounds()
    if b.isNone:
      return
    let x = wholeNumber(b[cstring"x"])
    let y = wholeNumber(b[cstring"y"])
    let width = wholeNumber(b[cstring"width"])
    let height = wholeNumber(b[cstring"height"])
    if x.read and y.read and width.read and height.read:
      result = (x: x.value, y: y.value, width: width.value,
                height: height.value)
  except:
    result = (x: 0, y: 0, width: 0, height: 0)

proc construct(constructor, options: JsObject): JsObject {.
    importjs: "(new #(#))".}
  ## `new constructor(options)`: `jsnew`, for a constructor held in a value
  ## (here a parameter) rather than named.

proc openDesktopWindow*(browserWindow, screen, options: JsObject;
                        launch: WindowLaunch; platform: cstring):
    DesktopWindow =
  ## A `BrowserWindow` (`browserWindow` is its constructor, `screen`
  ## Electron's `screen` module and `platform` the main process's
  ## `process.platform`), made with `options` — the caller's title, icon,
  ## frame and web preferences — and with `launch`'s size and minimum fitted
  ## to the work area of the display it opens on (`fitToOpeningDisplay`).
  ## `options` gains `width`, `height`, `minWidth` and `minHeight` and
  ## nothing else: the window is given no position, so it opens on that
  ## display (the module's header).
  let fit = fitToOpeningDisplay(screen, launch, platform)
  options["width"] = fit.launch.width
  options["height"] = fit.launch.height
  options["minWidth"] = fit.launch.minWidth
  options["minHeight"] = fit.launch.minHeight
  result.window = construct(browserWindow, options)
  result.launch = fit.launch
  result.area = fit.area
  result.bounds = boundsOf(result.window)

proc describeOpening*(opened: DesktopWindow): string =
  ## How the window opened, for the log line `index: window opens <this>`:
  ## its state first — `ci/test/plat69_window_chrome.nim` reads that word —
  ## then its size and position as the window reports them (a maximized
  ## window's are those it restores to), or the size it was made at when it
  ## reports none, and the work area it was fitted to.
  let b = opened.bounds
  let where =
    if b.width > 0 and b.height > 0:
      $b.width & "x" & $b.height & " at " & $b.x & "," & $b.y
    else:
      $opened.launch.width & "x" & $opened.launch.height &
        " (as made; the window reported no bounds)"
  result =
    if opened.launch.maximized: "maximized, restoring to " & where
    else: "windowed " & where
  if workAreaKnown(opened.area):
    result.add ", fitted to a " & $opened.area.width & "x" &
               $opened.area.height & " work area"
  else:
    result.add " (the work area could not be read)"
