## test_resize_watcher.nim — the resize watcher's Tier-1 half: the size it
## starts with, the size the environment gives when there is no terminal, and
## when it says the size moved.
##
## ## What only this file can say
##
## `host/resize.nim` turns SIGWINCH into two reactive signals. Its header puts
## the SIGNAL at Tier 2 (`tests/real_terminal/test_real_shell_geometry.nim`,
## through a real pty) and REFLOW in `app/tests/test_resize_reflow.nim`, through
## the in-process harness, which may not import this module. What is left is
## everything the watcher decides WITHOUT a signal, and all of it is observable
## with environment variables and a pipe descriptor:
##
##   * `sizeFromEnv`: "`$COLUMNS` / `$LINES`, or the fallback", and the fallback
##     is "80x24 rather than zero" (`FallbackRows`'s doc).
##   * `terminalSizeOf`: "TOTAL: never raises". A descriptor that is not a tty
##     is "an ordinary state for every piped run and every unit test", and the
##     answer there is `sizeFromEnv()`.
##   * `newResizeWatcher`: "A watcher whose signals already hold the CURRENT
##     size" — "Seeded rather than started at zero".
##   * `applySize`: "Write `size` into the signals, returning whether anything
##     moved"; `changes` counts "How many of those actually moved the
##     geometry", and the header's rule is "A caller repaints on `true` and
##     does nothing on `false`".
##   * `pump`: "Returns whether the geometry actually changed", and
##     `deliveries` counts "How many SIGWINCH notifications this watcher has
##     consumed" — so with no SIGWINCH pending, `pump` consumes nothing and
##     answers `false`.
##
## ## NO SIGNAL IS RAISED HERE, AND NONE CAN ARRIVE
##
## Nothing in this file sends SIGWINCH: delivery is Tier 2's. A SIGWINCH can
## still REACH this process from outside — the kernel sends one to the
## foreground process group whenever the terminal `just test-tui` runs in is
## resized — and the `pump` case is a statement about a watcher with nothing
## pending. So every case that makes a watcher runs inside `withWinchHeld`:
## SIGWINCH blocked and the self-pipe started afresh, so "nothing pending" is a
## fact the test arranged rather than an assumption about the window it ran in.
## The same template uninstalls the handler afterwards, which closes the
## self-pipe's two descriptors and leaves the process as it found it.
##
## ## THE EXPECTED SIZES ARE THIS FILE'S OWN
##
## Rule 6 of `docs/tui-testing.md`: no expected value is produced by the code
## under test. Every size below is a literal the test exported or chose, or the
## documented 80x24 written as `80` and `24`; none is read back from
## `sizeFromEnv` or `terminalSizeOf` and compared with itself.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test` template
## injects into its own scope; inside a `proc` that symbol is invisible, `check`
## takes its `else` branch, and the case still prints `[OK]` while
## `programResult` goes to 1.

import std/[os, posix, unittest]
import ../../../common/assertion_tally

import isonim/core/signals
from nim_termctl import terminalSize, uninstallWinchHandler

import ../host/resize

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 90

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const SizeVars = ["COLUMNS", "LINES"]
  ## The two variables `sizeFromEnv` reads.

var SigWinch {.importc: "SIGWINCH", header: "<signal.h>".}: cint
  ## Not declared by `std/posix`; `nim-termctl` imports it the same way.

proc newPipe(): array[2, cint] =
  ## A pipe, or an `OSError` naming the call: a fixture failure, never a
  ## silently zero descriptor (descriptor 0 is standard input).
  var fds: array[2, cint]
  if posix.pipe(fds) != 0:
    raiseOSError(osLastError(), "pipe()")
  fds

proc closeFd(fd: cint) =
  if posix.close(fd) != 0:
    raiseOSError(osLastError(), "close()")

proc snapshotEnv(names: openArray[string]): seq[(string, bool, string)] =
  for name in names:
    result.add((name, existsEnv(name), getEnv(name)))

proc restoreEnv(saved: seq[(string, bool, string)]) =
  for (name, present, value) in saved:
    if present:
      putEnv(name, value)
    else:
      delEnv(name)

template withEnvRestored(names: openArray[string]; body: untyped) =
  ## The body may set and unset `names` freely; each is put back as the
  ## process had it — set to its old value, or unset — however the body ends.
  let saved = snapshotEnv(names)
  try:
    body
  finally:
    restoreEnv(saved)

template withPipe(fds, body: untyped) =
  ## A pipe named `fds` for the body — the descriptor of a run that has no
  ## terminal — closed afterwards however the body ends.
  let fds = newPipe()
  try:
    body
  finally:
    closeFd(fds[0])
    closeFd(fds[1])

template withWinchHeld(body: untyped) =
  ## SIGWINCH BLOCKED for the body, and nim-termctl's self-pipe started afresh,
  ## so no signal can be pending while the body runs: one that arrives is held
  ## by the kernel and, after the handler is uninstalled below, discarded by
  ## SIGWINCH's default disposition. See the header.
  var winchOnly, previousMask: Sigset
  discard sigemptyset(winchOnly)
  discard sigaddset(winchOnly, SigWinch)
  let blockResult = pthread_sigmask(SIG_BLOCK, winchOnly, previousMask)
  if blockResult != 0:
    raiseOSError(OSErrorCode(blockResult), "pthread_sigmask(SIG_BLOCK)")
  # A FRESH SELF-PIPE: a byte queued before the hold, by a signal that reached
  # an earlier handler, cannot be mistaken for one pending now.
  # `newResizeWatcher` installs anew inside the body.
  uninstallWinchHandler()
  try:
    body
  finally:
    uninstallWinchHandler()
    discard pthread_sigmask(SIG_SETMASK, previousMask, winchOnly)

template ckSize(got: TerminalSize; wantCols, wantRows: int) =
  ## Both dimensions, each against a number the TEST wrote.
  let size = got
  checkpoint("size " & $size.cols & "x" & $size.rows & ", expected " &
             $wantCols & "x" & $wantRows)
  ck size.cols == wantCols
  ck size.rows == wantRows

proc sizeOrRaised(fd: cint): tuple[size: TerminalSize, raised: string] =
  ## `terminalSizeOf(fd)`, and what it raised if it raised ("" when it did
  ## not). The exception is caught to be REPORTED and asserted on — a raise
  ## fails the case by name — never to let the case pass.
  try:
    result.size = terminalSizeOf(fd)
  except CatchableError as e:
    result.raised = $e.name & ": " & e.msg

proc rawQueryRaises(fd: cint): bool =
  ## Whether nim-termctl's own `terminalSize`, the ioctl `terminalSizeOf`
  ## wraps, raises on `fd`. The positive twin of "never raises": it shows the
  ## descriptor is one the ioctl refuses, so the fallback is what is exercised.
  try:
    discard terminalSize(fd)
  except CatchableError:
    return true
  false

suite "Tier 1: the resize watcher without a signal":

  test "sizeFromEnv takes the columns from COLUMNS and the rows from LINES":
    # TWO DIFFERENT NUMBERS, both ways round: a reader that took both
    # dimensions from one variable, or crossed them, gets a dimension wrong.
    withEnvRestored(SizeVars):
      putEnv("COLUMNS", "100")
      putEnv("LINES", "30")
      ckSize(sizeFromEnv(), 100, 30)
      putEnv("COLUMNS", "30")
      putEnv("LINES", "100")
      ckSize(sizeFromEnv(), 30, 100)

  test "with neither variable the size is 80 columns by 24 rows":
    # `TerminalSize` is a named type because "`(80, 24)` versus `(24, 80)` is
    # a mistake a tuple invites", so the fallback is asserted field by field,
    # and each variable is shown to fall back on its own.
    withEnvRestored(SizeVars):
      delEnv("COLUMNS")
      delEnv("LINES")
      ckSize(sizeFromEnv(), 80, 24)
      putEnv("COLUMNS", "120")
      ckSize(sizeFromEnv(), 120, 24)
      delEnv("COLUMNS")
      putEnv("LINES", "50")
      ckSize(sizeFromEnv(), 80, 50)
      ck FallbackCols == 80
      ck FallbackRows == 24

  test "a zero, a negative or a non-number never becomes a dimension":
    # "80x24 rather than zero": a zero-sized shell "would report a layout
    # failure for what is really 'there is no screen here'" (`FallbackRows`'s
    # doc). So a zero falls back exactly as an unreadable value does.
    withEnvRestored(SizeVars):
      for (columns, lines) in [("0", "0"), ("-5", "-1"), ("wide", "tall"),
                               ("", "")]:
        checkpoint("COLUMNS='" & columns & "' LINES='" & lines & "'")
        putEnv("COLUMNS", columns)
        putEnv("LINES", lines)
        ckSize(sizeFromEnv(), 80, 24)
      # THE OTHER SIDE OF THE BOUNDARY, through the same call: one is a size.
      putEnv("COLUMNS", "1")
      putEnv("LINES", "1")
      ckSize(sizeFromEnv(), 1, 1)

  test "terminalSizeOf a pipe end, or -1, never raises and reads the environment":
    withEnvRestored(SizeVars):
      withPipe(fds):
        let descriptors = [fds[0], fds[1], cint(-1)]
        # THE POSITIVE TWIN FIRST: the query `terminalSizeOf` wraps DOES raise
        # on each of these descriptors, so what follows exercises the fallback
        # and not a descriptor that happened to answer.
        for fd in descriptors:
          ck rawQueryRaises(fd)
        putEnv("COLUMNS", "100")
        putEnv("LINES", "30")
        for fd in descriptors:
          let answer = sizeOrRaised(fd)
          checkpoint("terminalSizeOf(" & $fd & ") raised: '" & answer.raised &
                     "'")
          ck answer.raised == ""
          ckSize(answer.size, 100, 30)
        # …and with nothing exported, 80x24 through the same descriptors.
        delEnv("COLUMNS")
        delEnv("LINES")
        for fd in descriptors:
          let answer = sizeOrRaised(fd)
          checkpoint("terminalSizeOf(" & $fd & ") raised: '" & answer.raised &
                     "'")
          ck answer.raised == ""
          ckSize(answer.size, 80, 24)

  test "a new watcher's signals hold the current size, never zero":
    # A watcher started at 0 x 0 "would render one wrong frame on every
    # launch — and on a terminal nobody resizes, forever" (its doc).
    withEnvRestored(SizeVars):
      withWinchHeld:
        withPipe(fds):
          putEnv("COLUMNS", "100")
          putEnv("LINES", "30")
          # The OUTPUT side is the descriptor a watcher asks (`fd`'s doc), so
          # the pipe's write end stands for the terminal a TUI draws on.
          let w = newResizeWatcher(fds[1])
          ckSize(w.currentSize(), 100, 30)
          # The signals themselves — what a view binds to — and not only the
          # reader over them.
          ck w.width.val == 100
          ck w.height.val == 30
          ck w.fd == fds[1]
          ck w.deliveries == 0
          ck w.changes == 0
          # …and with nothing exported, the fallback: the seed follows the
          # environment rather than a constant.
          delEnv("COLUMNS")
          delEnv("LINES")
          let bare = newResizeWatcher(fds[1])
          ckSize(bare.currentSize(), 80, 24)
          ck bare.width.val == 80
          ck bare.height.val == 24

  test "applySize answers true, and counts a change, exactly when the size moved":
    # "A caller repaints on `true` and does nothing on `false`" (the header),
    # so an unchanged size must answer false and a change in EITHER dimension
    # must answer true — each asserted through the same call.
    withEnvRestored(SizeVars):
      withWinchHeld:
        withPipe(fds):
          putEnv("COLUMNS", "100")
          putEnv("LINES", "30")
          let w = newResizeWatcher(fds[1])
          # THE SAME SIZE AGAIN: nothing moved, so no repaint and no change.
          let same = w.applySize(TerminalSize(cols: 100, rows: 30))
          ck not same
          ck w.changes == 0
          ckSize(w.currentSize(), 100, 30)
          # ONLY THE HEIGHT MOVES: a change all the same.
          let taller = w.applySize(TerminalSize(cols: 100, rows: 40))
          ck taller
          ck w.changes == 1
          ckSize(w.currentSize(), 100, 40)
          ck w.height.val == 40
          # ONLY THE WIDTH MOVES.
          let wider = w.applySize(TerminalSize(cols: 120, rows: 40))
          ck wider
          ck w.changes == 2
          ckSize(w.currentSize(), 120, 40)
          ck w.width.val == 120
          # BOTH MOVE: still ONE change, because one call is one geometry.
          let both = w.applySize(TerminalSize(cols: 132, rows: 50))
          ck both
          ck w.changes == 3
          ckSize(w.currentSize(), 132, 50)
          # …and that size again is no change, so the first case above is about
          # "unchanged" and not about "first call".
          let again = w.applySize(TerminalSize(cols: 132, rows: 50))
          ck not again
          ck w.changes == 3
          ckSize(w.currentSize(), 132, 50)
          # None of it consumed a SIGWINCH: `applySize` is "the seam a test
          # drives without a signal".
          ck w.deliveries == 0

  test "pump with no SIGWINCH pending answers false and consumes nothing":
    withEnvRestored(SizeVars):
      withWinchHeld:
        withPipe(fds):
          putEnv("COLUMNS", "100")
          putEnv("LINES", "30")
          let w = newResizeWatcher(fds[1])
          # THE ENVIRONMENT MOVES AFTER THE WATCHER WAS MADE, so a pump that
          # re-read the size with no signal to answer would find 132 columns
          # and report a change nothing announced.
          putEnv("COLUMNS", "132")
          let pumped = w.pump()
          checkpoint("after pump: " & w.describe())
          ck not pumped
          ck w.deliveries == 0
          ck w.changes == 0
          ckSize(w.currentSize(), 100, 30)
          # THE POSITIVE TWIN: what `pump` does once a signal IS pending —
          # re-read the descriptor's size and apply it — does move this
          # watcher, so the `false` above is the absent signal's and not the
          # size's. (A delivery itself is Tier 2's, in
          # `test_real_shell_geometry.nim`.)
          let reread = w.applySize(terminalSizeOf(w.fd))
          ck reread
          ck w.changes == 1
          ckSize(w.currentSize(), 132, 30)
          # …and a second pump, still with nothing pending, is false again and
          # keeps the size it was given.
          let pumpedAgain = w.pump()
          ck not pumpedAgain
          ck w.deliveries == 0
          ckSize(w.currentSize(), 132, 30)

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
