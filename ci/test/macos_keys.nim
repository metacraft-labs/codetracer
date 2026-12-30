## macos_keys.nim — `wtype`'s arguments, typed into ONE process on macOS.
##
##   macos_keys [--plan] <wtype arguments…>
##   macos_keys --preflight
##
## The window lanes type through `ci/test/wtype-keys.sh`, whose Linux branch is
## `wtype` on a headless sway. On macOS there is no compositor seat to plug a
## virtual keyboard into; the key is posted by GuiAssert's signed input bundle
## (`gui_assert/input_app`, `GuiAssertInput.app`) to the window's process with
## `CGEventPostToPid`. It is a real OS-level key event, delivered without a
## focus change, and refused (`denied`) when the bundle holds no grant —
## never reported as typed.
##
## The arguments are `wtype`'s, so a lane's key script is one string for both
## platforms:
##
##   text            each character typed (US key code, Shift for upper case
##                   and shifted symbols), with the modifiers held at that point
##   -M <mod>        press a modifier (shift, ctrl, alt, logo/win/super)
##   -m <mod>        release it
##   -k <keysym>     one named key (xkb keysym: Down, Return, Escape, F12, …),
##                   with the modifiers held
##   -s <ms>         wait
##   -d <ms>         the gap between keys from here on (at least
##                   `MinKeyGapMs`, also between a key's press and release)
##   --              the next argument is text even if it starts with `-`
##
## The target is `GPUI_KEYS_TARGET_PID`, or else the newest process named
## `GPUI_KEYS_TARGET_NAME` — waited for, because a lane starts its typist
## before the window. `--plan` prints the batches and waits instead of posting
## (no target, no macOS needed): that is how the translation is checked.

import std/[os, osproc, sequtils, strutils, times]
import gui_assert/input        # KeyModifier
import gui_assert/input_app    # KeyEvent, charEvent, cgFlags, postKeys

type
  StepKind = enum skPost, skSleep
  Step = object
    case kind: StepKind
    of skPost:
      events: seq[KeyEvent]
      gapMs: int
    of skSleep:
      ms: int

const keysymCodes = [
  # xkb keysym -> macOS virtual key code.
  ("Return", 36), ("KP_Enter", 76), ("Tab", 48), ("ISO_Left_Tab", 48),
  ("space", 49), ("BackSpace", 51), ("Escape", 53), ("Delete", 117),
  ("Home", 115), ("End", 119), ("Prior", 116), ("Page_Up", 116),
  ("Next", 121), ("Page_Down", 121), ("Left", 123), ("Right", 124),
  ("Down", 125), ("Up", 126), ("minus", 27), ("equal", 24),
  ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97),
  ("F7", 98), ("F8", 100), ("F9", 101), ("F10", 109), ("F11", 103),
  ("F12", 111),
]

proc modifierOf(name: string): KeyModifier =
  case name.toLowerAscii
  of "shift": modShift
  of "ctrl", "control": modControl
  of "alt", "altgr", "option": modOption
  of "logo", "win", "super", "cmd", "command": modCommand
  else: quit("macos_keys: unknown modifier '" & name & "'", 2)

const usShiftPairs = "`~1!2@3#4$5%6^7&8*9(0)-_=+[{]}\\|;:'\",<.>/?"

proc shifted(c: char; mods: set[KeyModifier]): char =
  ## The character a US keyboard types for `c` with the held modifiers: with
  ## Shift held (`-M shift q`), `q` types `Q` and `[` types `{`, as `wtype`'s
  ## keymap delivers them on Linux.
  if modShift notin mods: return c
  if c in {'a' .. 'z'}: return toUpperAscii(c)
  var i = 0
  while i + 1 < usShiftPairs.len:
    if usShiftPairs[i] == c: return usShiftPairs[i + 1]
    i += 2
  c

proc keysymEvent(name: string; mods: set[KeyModifier]): KeyEvent =
  for (sym, code) in keysymCodes:
    if sym == name:
      return KeyEvent(keyCode: code, flags: cgFlags(mods))
  if name.len == 1 and name[0] in {' ' .. '~'}:
    return charEvent(name[0], mods)
  quit("macos_keys: no macOS key for keysym '" & name & "'", 2)

const MinKeyGapMs = 30
  ## The least time between two posted events, a key's press and its
  ## release included. With none, a GPUI window on macOS drops keys at
  ## random: measured on an M3, four keys each posted by its own helper
  ## launch arrived 1, 2, 3, 4 and 3 times of 4 over five runs with no gap,
  ## and 4 of 4 in all five with 30 ms (activating the window first did not
  ## help). wtype's default gap of 0 is kept on Linux, where it is reliable.

proc plan(args: seq[string]): seq[Step] =
  ## The batches to post and the waits between them, in order.
  var mods: set[KeyModifier] = {}
  var gap = MinKeyGapMs
  var batch: seq[KeyEvent] = @[]
  var steps: seq[Step] = @[]
  template flush() =
    if batch.len > 0:
      steps.add Step(kind: skPost, events: batch, gapMs: gap)
      batch = @[]
  var i = 0
  template need(): string =
    (if i + 1 >= args.len: quit("macos_keys: " & args[i] & " needs a value", 2)
     inc i
     args[i])
  var textOnly = false
  while i < args.len:
    let a = args[i]
    if textOnly or not a.startsWith("-") or a == "-":
      for c in a:
        if c in {' ' .. '~'}: batch.add charEvent(shifted(c, mods), mods)
        else: quit("macos_keys: cannot type " & repr(c), 2)
      textOnly = false
    else:
      case a
      of "--": textOnly = true
      of "-M": mods.incl modifierOf(need())
      of "-m": mods.excl modifierOf(need())
      of "-k": batch.add keysymEvent(need(), mods)
      of "-s":
        let ms = parseInt(need())
        flush()
        steps.add Step(kind: skSleep, ms: ms)
      of "-d":
        let ms = parseInt(need())
        flush()
        gap = max(ms, MinKeyGapMs)
      else: quit("macos_keys: unsupported wtype option '" & a & "'", 2)
    inc i
  flush()
  steps

proc targetPid(): int =
  let byPid = getEnv("GPUI_KEYS_TARGET_PID")
  if byPid.len > 0: return parseInt(byPid)
  let name = getEnv("GPUI_KEYS_TARGET_NAME")
  if name.len == 0:
    quit("macos_keys: set GPUI_KEYS_TARGET_PID or GPUI_KEYS_TARGET_NAME", 2)
  let deadline = epochTime() + parseFloat(getEnv("GPUI_KEYS_WAIT_S", "60"))
  while true:
    let (o, code) = execCmdEx("pgrep -nx " & quoteShell(name))
    if code == 0 and o.strip.len > 0: return parseInt(o.strip.splitLines[0])
    if epochTime() > deadline:
      quit("macos_keys: no process named '" & name & "' appeared", 6)
    sleep(250)

when isMainModule:
  var args = commandLineParams()
  if args.len == 1 and args[0] == "--preflight":
    # Which grants the input bundle holds; exit 0 only when one would deliver.
    let r = inputPreflight()
    echo "post_event_access=", r.postEventAccess, " ax_trusted=", r.axTrusted
    quit(if r.postEventAccess or r.axTrusted: 0 else: 4)
  let dry = args.len > 0 and args[0] == "--plan"
  if dry: args = args[1 .. ^1]
  let steps = plan(args)
  if dry:
    for s in steps:
      case s.kind
      of skSleep: echo "sleep ", s.ms
      of skPost:
        echo "post gap=", s.gapMs, " ",
          s.events.mapIt(encodeKeyEvent(it)).join(" ")
    quit(0)
  var pid = 0
  for s in steps:
    case s.kind
    of skSleep: sleep(s.ms)
    of skPost:
      if pid == 0: pid = targetPid()
      try:
        let r = postKeys(pid, s.events, delayMs = s.gapMs)
        echo "posted ", r.eventsPosted, "/", r.eventsRequested, " to pid ", pid,
          " post_event_access=", r.postEventAccess, " ax_trusted=", r.axTrusted
      except InputAppError as e:
        stderr.writeLine e.msg
        quit(4)
