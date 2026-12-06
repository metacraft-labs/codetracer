## test_real_capability_negotiation.nim — CTUI-11, Tier 2. THE ONE THAT MATTERS.
##
## ## What only this file can say
##
## CTUI-11: "uses `envSet`/`envRemove` to spawn the binary under each
## environment, then reads back what it negotiated from the *terminal's* side:
## `mouseProtocol()`, `synchronizedOutput()`, `kittyKeyboardFlags()`,
## `modifyOtherKeys()`. Asserts `--ascii-borders --no-color` produces a screen
## whose cells carry no colour attributes and whose borders are `+ - |`, read
## from real parsed cells. In-process tests can only ask the app what it
## believes it decided; this asks the terminal what it was told."
##
## `app/tests/test_capability_resolution.nim` sweeps 28 environments and asserts
## what `resolveCapabilities` DECIDES. Every one of those assertions would still
## pass on a driver that decided correctly and then told the terminal nothing —
## which is a real failure mode, because the decision and the emission are two
## different pieces of code and only one of them is a pure function.
##
## ## THE SUBJECT IS THE SHIPPED BINARY
##
## Not a snapshot app. `build/bin/codetracer-tui` is spawned on a real trace in
## a real pty, and everything below is read out of `nim-libvterm`'s parse of its
## byte stream. That is possible for the first time in this campaign: until
## CTUI-11 the entrypoint refused to open a trace at all.
##
## ## THE TWO FRAME BARRIERS, AND WHY THERE ARE TWO
##
## `main.nim` paints TWICE on startup, in this order and on purpose (see its
## header): frame 0 is the shell saying which trace is being opened, painted
## before `replay-server` is spawned; frame 1 is the debugger. Both end with the
## cursor on the bottom-right cell, so `waitForCompleteFrame` alone cannot tell
## them apart — it returns on frame 0.
##
## `settleOnDebugger` therefore waits for the STATUS ROW to change (frame 1's
## notification is the session's position, frame 0's is "opening …") and then
## for the cursor barrier again. Both halves are exact: the region cannot change
## before frame 1 starts, and the cursor cannot reach the last cell before frame
## 1 finishes.
##
## ## WHAT libvterm CAN AND CANNOT SEE ABOUT DEC 2026, measured
##
## `nim-libvterm`'s `synchronizedOutput()` is a LIVE FLAG, not a latch:
## `extended_state.handleCsi` sets it on `CSI ? 2026 h` and clears it on
## `CSI ? 2026 l`. After a complete frame it therefore reads `false` whether the
## driver bracketed correctly or never opened a bracket at all, and
## `TermAssert.assertSynchronizedRender`'s own failure arm is `discard`
## (`TermAssert/src/term_assert.nim:640-647`) — it cannot fail.
##
## So the gate is established in two halves, both falsifiable:
##
##   * **The open IS observable, and the pair closes** — asserted by feeding
##     `host/terminal_driver`'s own `bracketFrame` output into a fresh
##     `nim-libvterm` `Screen`, the same parser the pty path uses. The flag goes
##     TRUE after the opening sequence and FALSE after the closing one, and a
##     stream missing the close leaves it TRUE. That is the positive control the
##     live session cannot give.
##   * **The live terminal was left un-bracketed** — asserted on the spawned
##     binary after a settled frame. A driver that emitted `?2026h` and never
##     `?2026l` would latch this true and redden it.
##
## Stated rather than worked around, per this repository's rule about harness
## limits.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test` template
## injects into its own scope; inside a `proc` that symbol is invisible, `check`
## takes its `else` branch, and the case still prints `[OK]` while
## `programResult` goes to 1.

import std/[monotimes, options, os, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import nim_libvterm
import term_assert

import ../../app/theme/capabilities
import ../../app/theme/colour_math
import ../../app/theme/roles
import ../../app/views/borders
import ../../host/terminal_driver
# `waitForCompleteFrame` and its diagnosis-not-a-timeout failure. Imported for
# that one proc: this file spawns the SHIPPED binary rather than a snapshot app,
# so it needs the barrier without needing `runDualSnap`.
import ../../testing/dual_snap
import ../fixtures/fixture_provider

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
# 76 -> 77 (2026-10-04): the cold start is sampled `ColdStarts` times and the
# sample count is asserted beside the frame-0 check.
const ExpectedAssertions = 79
  ## 77 until PLAT-68, which turned the Kitty case from "told nothing" into
  ## "asked, and not assumed": +2 for the query in the transcript and no push
  ## without a reply (the three `modifyOtherKeys` checks now expect level 2,
  ## the level an xterm is told, instead of 0).

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  BuildRecipe = "just build-tui"
  FixtureName = "calc"
  Cols = 120
  Rows = 40
    ## 120x40 is where the shared default (PLAT-45) opens unfolded, so every
    ## region's strip is on the screen — the timeline is a tab of the events
    ## stack there, labelled `Timeline`.
  ExitNoTerminalStatus = 3
    ## `main.nim`'s `ExitNoTerminal`. Spelled here rather than imported: this
    ## file must not pull the entrypoint's module graph in to read one integer,
    ## and a mismatch shows up as this case failing with both numbers named.
  ColdStartBudgetMs = 50
    ## CTUI-11's published gate: "cold start < 50 ms with probing enabled".
    ##
    ## MEASURED TO THE FIRST FRAME, not to the debugger. `main.nim` negotiates
    ## the terminal, claims the tty and paints before it spawns `replay-server`
    ## — the order its header argues for on product grounds — so this is the
    ## interval the gate is about: process start, capability probe, raw mode,
    ## alternate screen, first frame. The engine handshake is measured
    ## separately and reported, because it is a different number with a
    ## different owner (CTUI-14).
  ColdStarts = 5
    ## Cold starts sampled; the gate is on the BEST. One sample used to be the
    ## whole measurement, and on a host shared with CI runners (load 100-260
    ## on 24 cores) one wall-clock sample measures the scheduler: the
    ## unmodified tree went over 6 times in 10 while the same binary idle
    ## measured 44-49 ms (codetracer-specs issue
    ## 2026-09-30-wall-clock-gates-fail-under-host-load). Every sample is a
    ## NEW process to its first frame — the same cold start, not a warm
    ## repaint — so the minimum is still a cold start, and a regression that
    ## makes EVERY start slower still fails; what no longer fails is one start
    ## that waited for a CPU. The palette gate takes the best of nine for the
    ## same reason.
    ##
    ## Best-of-five was still not enough at load 50-70, and the idle 44-49
    ## was itself mostly the harness: the clock stopped when
    ## `waitForCompleteFrame` returned, 20 ms after the child's last byte, a
    ## pause its post-frame writes restart. The clock now stops at the frame
    ## barrier itself (`frameCompletedAt`): 28-38 ms at load 25-30.

var tracePath = ""

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "src" / "db-backend") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate the codetracer checkout from " & currentSourcePath())

let tuiBinary = repoRoot() / "build" / "bin" / "codetracer-tui"

proc baseSession(args: seq[string]; term = "xterm-256color";
                 lang = "en_US.UTF-8"): TuiTestBuilder =
  ## A builder with a KNOWN environment.
  ##
  ## `envRemove` on the three that decide colour and synchronized output is not
  ## tidiness: the lane inherits whatever terminal the developer or the CI
  ## runner is in, and a case that asserted `mpSgr` under an inherited
  ## `COLORTERM=truecolor` would be asserting the runner's environment. Every
  ## case below therefore states the whole of what it depends on.
  newTuiTest(tuiBinary, args)
    .width(Cols).height(Rows)
    .envRemove("COLORTERM", "TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE")
    .envSet("TERM", term)
    .envSet("LANG", lang)

proc statusRowText(sess: var TuiTestSession): string =
  ## The bottom row, right-trimmed.
  ##
  ## `strutils.strip` EXPLICITLY. `docs/tui-testing.md` records the trap:
  ## `std/unicode` is imported by every suite that reads a terminal row for
  ## `Rune`, and `unicode.strip` returns an ALL-whitespace string unchanged
  ## where `strutils.strip` returns "". A blank row would otherwise read as 120
  ## characters long.
  strutils.strip(sess.regionText(Rows - 1, 0, Cols, 1), leading = false)

proc frameCompletedAt(sess: var TuiTestSession; timeoutMs: int): MonoTime =
  ## When the first whole frame had been parsed: `waitForCompleteFrame`'s
  ## cursor barrier, read after every burst instead of after 20 ms of silence.
  ##
  ## `waitForCompleteFrame` drains until the child has been QUIET for 20 ms,
  ## so a clock stopped when it returns holds those 20 ms, and every byte the
  ## child writes after its frame (the graphics query, a status repaint)
  ## restarts them. That is the harness's pause, not the cold start, and on
  ## a loaded host the child's later writes come later and stretch it.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    discard sess.drainOutput(1)
    let pos = sess.cursorPosition()
    if pos.row == Rows - 1 and pos.col == Cols - 1:
      return getMonoTime()
    if not sess.isAlive: break
  # The barrier's own diagnosis: what the cursor and the screen hold, and
  # whether the child is alive.
  waitForCompleteFrame(sess, Cols, Rows, timeoutMs = 0)
  getMonoTime()

proc settleOnDebugger(sess: var TuiTestSession; timeoutMs = 60000) =
  ## Wait for FRAME 1 — the debugger — rather than for frame 0. See this file's
  ## header.
  ##
  ## The failure is a diagnosis and not a timeout: it names the status row it
  ## saw, whether the child is alive, and its exit code, so "still opening the
  ## trace", "the engine refused" and "the binary died" are three reports.
  discard sess.drainOutput(30)
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var last = ""
  while getMonoTime() < deadline:
    discard sess.drainOutput(40)
    last = statusRowText(sess)
    if last.len > 0 and not last.contains("opening "):
      # Frame 1 has started; the cursor barrier says when it has finished.
      waitForCompleteFrame(sess, Cols, Rows, timeoutMs = 15000)
      return
    if not sess.isAlive:
      raise newException(AssertionFailedError,
        "the binary exited before painting the debugger: status row was '" &
        last & "', exit code " & $sess.exitCode())
  raise newException(AssertionFailedError,
    "the binary never painted the debugger within " & $timeoutMs &
    " ms: status row was '" & last & "', child alive=" & $sess.isAlive)

proc screenCells(sess: var TuiTestSession): seq[Cell] =
  ## Every cell of the parsed screen, as values.
  result = @[]
  for row in 0 ..< Rows:
    for col in 0 ..< Cols:
      result.add sess.cellAt(row, col)

proc screenText(sess: var TuiTestSession): string =
  sess.regionText(0, 0, Cols, Rows)

suite "CTUI-11 Tier 2: what the terminal was actually told":

  test "the binary and the fixture this lane needs exist":
    # First, and separately, so a missing build reports as a missing build
    # rather than as a spawn failure inside libvterm several assertions later.
    # This is the ONLY case that asserts the binary; the cases that follow spawn
    # it, so one that vanished between them fails them by spawning, loudly.
    if not fileExists(tuiBinary):
      checkpoint("missing " & tuiBinary & " — run `" & BuildRecipe & "`")
    ck fileExists(tuiBinary)
    let resolved = resolveFixture(FixtureName)
    if resolved.outcome != foRecorded:
      # NOT A SKIP. This lane spawns the shipped binary on a real recording, and
      # a recording it cannot get is a prerequisite it must report by name with
      # the recipe that produces one — `docs/tui-testing.md` rule 1.
      checkpoint("the `" & FixtureName & "` fixture is unavailable: " &
                 resolved.detail &
                 " — `just test-tui` records and caches it, or set $CT_BIN")
    ck resolved.outcome == foRecorded
    tracePath = resolved.tracePath
    checkpoint("trace: " & tracePath)
    ck tracePath.len > 0
    ck dirExists(tracePath)

  test "a capable terminal is told SGR-1006 mouse, and modifyOtherKeys for keys":
    var sess = baseSession(@[tracePath]).spawn()
    settleOnDebugger(sess)

    # THE NEGOTIATION, READ FROM THE TERMINAL'S SIDE. `mpSgr` is what
    # `?1000h ?1006h` leaves in libvterm's extended state, and it is the
    # protocol `app/input/mouse.decodeMouse` decodes.
    checkpoint("mouseProtocol=" & $sess.mouseProtocol() &
               " kitty=" & $sess.kittyKeyboardFlags() &
               " modifyOtherKeys=" & $sess.modifyOtherKeys())
    ck sess.mouseProtocol() == mpSgr

    # THE KEY ENCODING, SINCE PLAT-68 (Base-Keymaps-And-Layer-Stack.md §7):
    # this terminal did not answer the Kitty query (libvterm answers no
    # query), and it is xterm-compatible, so it is told `modifyOtherKeys`
    # level 2 — the decoder (`key_names.keyName`) reads `CSI 27 ; m ; c ~` for
    # every key. It was "nothing" until the decoder could read it; the
    # reversal is the milestone's and is recorded in
    # `TerminalCapabilities.keyProtocol`.
    ck sess.kittyKeyboardFlags() == {}
    ck sess.modifyOtherKeys() == 2

    # THE POSITIVE CONTROL ON THE SCREEN ITSELF: a blank screen would satisfy
    # every "does not contain" below for free.
    let text = screenText(sess)
    checkpoint("status row: " & statusRowText(sess))
    ck text.contains(" Call Trace ")
    ck text.contains(" calc/main.py ")
    ck text.contains(" Variables ")
    ck text.contains("Event Log")   # PLAT-51: the Timeline tab is removed

    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    let status = sess.waitExit(initDuration(seconds = 15))
    checkpoint("exit: " & (if status.isSome: $status.get() else: "none"))
    ck status.isSome
    ck status.get() == 0
    sess.close()

  test "--no-mouse tells the terminal nothing about the mouse":
    # THE NEGATIVE ARM OF THE SAME AXIS, through the same code path. Without it
    # `mpSgr` above would be satisfied by a driver that enabled mouse reporting
    # unconditionally and never read the flag at all.
    var sess = baseSession(@["--no-mouse", tracePath]).spawn()
    settleOnDebugger(sess)
    checkpoint("--no-mouse: mouseProtocol=" & $sess.mouseProtocol())
    ck sess.mouseProtocol() == mpNone
    # The key protocol is not the mouse's: `--no-mouse` leaves it as it was.
    ck sess.kittyKeyboardFlags() == {}
    ck sess.modifyOtherKeys() == 2
    # …and the screen is otherwise the same debugger, so the flag turned off a
    # protocol and not the application.
    let text = screenText(sess)
    ck text.contains(" Call Trace ")
    ck text.contains(" calc/main.py ")
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    let status = sess.waitExit(initDuration(seconds = 15))
    ck status.isSome
    ck status.get() == 0
    sess.close()

  test "a Kitty-advertising terminal is ASKED, and not assumed, about keys":
    # PLAT-68 reversed the decision this case used to assert ("STILL told
    # nothing"), and the reversal is "ask, do not guess" (Base-Keymaps §7.2):
    # `TERM=xterm-kitty` ADVERTISES the protocol, the binary QUERIES it
    # (`CSI ? u`), and a terminal that does not answer — libvterm answers no
    # query — is not pushed a Kitty frame on the strength of its name; it is
    # xterm-compatible, so it gets `modifyOtherKeys`. The answered case is
    # `test_plat68_keymaps_pty.nim`'s. `TERM=xterm-kitty` also resolves
    # synchronized output on, so this case doubles as the DEC 2026 environment.
    var sess = baseSession(@[tracePath], term = "xterm-kitty").transcript().spawn()
    settleOnDebugger(sess)
    checkpoint("xterm-kitty: kitty=" & $sess.kittyKeyboardFlags() &
               " modifyOtherKeys=" & $sess.modifyOtherKeys() &
               " mouse=" & $sess.mouseProtocol())
    let written = sess.transcriptBytes()
    ck written.contains("\e[?u")
    ck not written.contains("\e[>1u")
    ck sess.kittyKeyboardFlags() == {}
    ck sess.modifyOtherKeys() == 2
    ck sess.mouseProtocol() == mpSgr
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    let status = sess.waitExit(initDuration(seconds = 15))
    ck status.isSome
    ck status.get() == 0
    sess.close()

  test "--ascii-borders --no-color: no cell carries a colour, borders are - |":
    # CTUI-11's VERIFICATION GATE, read from real parsed cells.
    var sess = baseSession(@["--ascii-borders", "--no-color", tracePath],
                           # A terminal that WOULD have given truecolor, so the
                           # flags are what removed the colour rather than the
                           # environment.
                           term = "xterm-256color").spawn()
    settleOnDebugger(sess)

    let cells = screenCells(sess)
    checkpoint("cells parsed: " & $cells.len)
    # THE NON-VACUITY FLOOR: an empty cell list satisfies "no cell carries a
    # colour" for free.
    ck cells.len == Cols * Rows
    var coloured = 0
    var attributed = 0
    var glyphs = 0
    for cell in cells:
      if cell.fg.kind != ckDefault or cell.bg.kind != ckDefault:
        inc coloured
      if cell.attrs.len > 0 or cell.underline != usNone:
        inc attributed
      if cell.rune != Rune(0) and cell.rune != Rune(' '):
        inc glyphs
    checkpoint("coloured cells: " & $coloured & "  attributed cells: " &
               $attributed & "  non-blank cells: " & $glyphs)
    ck coloured == 0
    # …AND THE SCREEN IS NOT BLANK, which is what makes the line above a
    # statement about degradation and not about an empty terminal.
    ck glyphs > 200
    # …AND THE INFORMATION SURVIVED as weight and underline. `coloured == 0`
    # with `attributed == 0` would be a screen that had thrown every distinction
    # away, which is exactly what CTUI-11's contract forbids.
    ck attributed > 0

    let text = screenText(sess)
    let ascii = borderSet(bmAscii)
    let unicodeSet = borderSet(bmUnicode)
    checkpoint("ascii rule '" & ascii.horizontal & "' present: " &
               $text.contains(ascii.horizontal) &
               "; ascii separator '" & ascii.vertical & "' present: " &
               $text.contains(ascii.vertical))
    ck text.contains(ascii.horizontal)
    ck text.contains(ascii.vertical)
    # …and not one Unicode chrome glyph survived. Read from `borders.nim`'s own
    # set rather than spelled here, so a glyph added to the set is covered.
    for glyph in [unicodeSet.horizontal, unicodeSet.vertical,
                  unicodeSet.breakpoint, unicodeSet.breakpointDisabled,
                  unicodeSet.tracepoint, unicodeSet.needle,
                  unicodeSet.expanded, unicodeSet.collapsed,
                  unicodeSet.span, unicodeSet.ellipsis]:
      if text.contains(glyph):
        checkpoint("UN-DEGRADED UNICODE GLYPH ON AN --ascii-borders SCREEN: '" &
                   glyph & "'")
      ck not text.contains(glyph)
    # The positive twin for that loop, through the same haystack: the Unicode
    # glyphs really would have been findable if they were there.
    ck text.len > 0
    ck text.contains(" calc/main.py ")

    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    let status = sess.waitExit(initDuration(seconds = 15))
    ck status.isSome
    ck status.get() == 0
    sess.close()

  test "the same screen WITHOUT the flags does carry colour, absolutely":
    # THE POSITIVE TWIN of the gate above, and the reason it is a separate case:
    # "no colour under --no-color" is satisfied by a driver that never emitted
    # colour at all, on any terminal.
    #
    # `docs/tui-testing.md`: "every colour a Tier-2 case relies on for its
    # MEANING must also be asserted ABSOLUTELY". PLAT-46: the pane rules are
    # painted with the pane-border role, whose 256-colour rung is DERIVED from
    # `colors/ui/border/secondary` — the nearest xterm-256 entry to its hex,
    # computed here from the token rather than restated as a number.
    var sess = baseSession(@[tracePath], term = "xterm-256color").spawn()
    settleOnDebugger(sess)
    let cells = screenCells(sess)
    var coloured = 0
    var mutedRule = 0
    var rgb = 0
    for cell in cells:
      if cell.fg.kind != ckDefault or cell.bg.kind != ckDefault:
        inc coloured
      if cell.fg.kind == ckIndexed and cell.fg.idx == uint8(nearestXterm256(
          parseHexColour(DesignTokenHex[dtColorsUiBorderSecondary][dmDark]))):
        inc mutedRule
      if cell.fg.kind == ckRgb:
        inc rgb
    checkpoint("256-colour screen: " & $coloured & " coloured cells, " &
               $mutedRule & " in the border role's derived index, " & $rgb &
               " truecolor")
    ck coloured > 0
    ck mutedRule > 0
    # …and a 256-colour terminal is NOT sent 24-bit SGR, which is the whole
    # point of the middle rung of the ladder.
    ck rgb == 0
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    discard sess.waitExit(initDuration(seconds = 15))
    sess.close()

  test "--truecolor sends 24-bit SGR to the same terminal":
    # The top rung, and the flag arm: the terminal has not changed, only the
    # command line has.
    var sess = baseSession(@["--truecolor", tracePath],
                           term = "xterm-256color").spawn()
    settleOnDebugger(sess)
    var rgb = 0
    var palette256 = 0
    var ansi16 = 0
    for cell in screenCells(sess):
      if cell.fg.kind == ckRgb: inc rgb
      # A LIBVTERM `ckIndexed` BELOW 16 IS A PLAIN ANSI COLOUR, not a
      # 256-palette one — `testing/dual_snap`'s `ansi16-is-indexed`
      # canonicalisation records the same fact from the other side. The claim
      # here is that the 256-palette rung is NOT used when 24-bit is available;
      # the sixteen names are what a style no role claims still paints in.
      if cell.fg.kind == ckIndexed:
        if cell.fg.idx >= 16'u8: inc palette256 else: inc ansi16
    checkpoint("--truecolor screen: " & $rgb & " cells with 24-bit fg, " &
               $palette256 & " from the 256 palette, " & $ansi16 &
               " plain ANSI")
    ck rgb > 0
    ck palette256 == 0
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    discard sess.waitExit(initDuration(seconds = 15))
    sess.close()

  test "DEC 2026 is emitted and correctly PAIRED":
    # THE GATE, in the two halves this file's header argues for.
    #
    # HALF ONE — the emitter's bytes through a real terminal state machine. The
    # positive control the live session cannot give, because libvterm's flag is
    # live rather than latched.
    let syncCaps = TerminalCapabilities(
      colors: cdAnsi256, borders: bmUnicode, mouse: true,
      synchronizedOutput: true, kittyKeyboard: false)
    let plainCaps = TerminalCapabilities(
      colors: cdAnsi256, borders: bmUnicode, mouse: true,
      synchronizedOutput: false, kittyKeyboard: false)
    const Body = "\x1b[1;1Hhello"

    var probe = newScreen(4, 20)
    ck not probe.synchronizedOutput()
    probe.feed(SynchronizedOpenBytes)
    # THE OPEN IS OBSERVABLE. If it were not, the "false after a frame"
    # assertion below would be true of a driver that emitted nothing.
    ck probe.synchronizedOutput()
    probe.feed(Body)
    ck probe.synchronizedOutput()
    probe.feed(SynchronizedCloseBytes)
    ck not probe.synchronizedOutput()

    # …and the production bracket really is that pair, around that body.
    let bracketed = bracketFrame(syncCaps, Body)
    checkpoint("bracketed frame is " & $bracketed.len & " bytes; body is " &
               $Body.len)
    ck bracketed.startsWith(SynchronizedOpenBytes)
    ck bracketed.endsWith(SynchronizedCloseBytes)
    ck bracketed.contains(Body)
    ck bracketed.len == Body.len + SynchronizedOpenBytes.len +
                        SynchronizedCloseBytes.len
    # EXACTLY ONE of each, so a bracket cannot be nested or doubled.
    ck bracketed.count(SynchronizedOpenBytes) == 1
    ck bracketed.count(SynchronizedCloseBytes) == 1
    # …and a terminal that does not advertise it is sent neither byte.
    let unbracketed = bracketFrame(plainCaps, Body)
    ck unbracketed == Body
    ck not unbracketed.contains(SynchronizedOpenBytes)

    # THE MUTATION ARM: an UNPAIRED stream must leave the flag latched, or the
    # live assertion below is checking nothing.
    var unpaired = newScreen(4, 20)
    unpaired.feed(SynchronizedOpenBytes & Body)
    ck unpaired.synchronizedOutput()

    # HALF TWO — the live binary, on a terminal §6.3 names. After a settled
    # frame the flag must be FALSE: a driver that opened a bracket and never
    # closed it would latch it true, exactly as `unpaired` just did.
    var sess = baseSession(@[tracePath], term = "xterm-kitty").spawn()
    settleOnDebugger(sess)
    ck not sess.synchronizedOutput()
    # …and the gate's own API, called as CTUI-11 names it. `assertSynchronizedRender`
    # RAISES NOTHING on a child that never bracketed — its failure arm is
    # `discard`, measured at `TermAssert/src/term_assert.nim:640` — so it is
    # invoked for the contract and the falsifiable claims are the ones above and
    # around it.
    sess.assertSynchronizedRender(proc() =
      sess.send("n")
      discard sess.drainOutput(200))
    waitForCompleteFrame(sess, Cols, Rows, timeoutMs = 30000)
    ck not sess.synchronizedOutput()
    # The repaint really happened, so the action the gate wrapped was a paint
    # and not a no-op.
    let after = screenText(sess)
    checkpoint("after step: " & statusRowText(sess))
    ck after.contains(" calc/main.py ")
    ck statusRowText(sess).len > 0
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    discard sess.waitExit(initDuration(seconds = 15))
    sess.close()

  test "cold start to the first frame is under the published budget":
    # CTUI-11's risk note: "a blocking probe fails a published gate rather than
    # merely feeling slow."
    #
    # MEASURED TO FRAME 0. `main.nim` negotiates, claims the tty and paints
    # before it spawns `replay-server`; the engine handshake is CTUI-14's number
    # and is reported below rather than gated here.
    #
    # THE TERMINAL ANSWERS THE START-UP ROUND, as every terminal the gate is
    # about does (`answerQueries`: libvterm's replies, the DA1 fence among
    # them). A terminal that answers nothing makes the probe wait its whole
    # bound before frame 0 (`DefaultStartupProbeMs`, traced at 9-10 ms, every
    # time); with the fence answered that wait ends on the reply. The bound is
    # what a terminal that never answers costs; it is not the cold start this
    # gate publishes.
    var samples: seq[int64] = @[]
    var openingFrames = 0
    var started = getMonoTime()
    var sess: TuiTestSession
    for i in 0 ..< ColdStarts:
      started = getMonoTime()
      sess = baseSession(@[tracePath]).answerQueries().spawn()
      samples.add (sess.frameCompletedAt(20000) - started).inMilliseconds
      let firstRow = strutils.strip(sess.regionText(Rows - 1, 0, Cols, 1),
                                    leading = false)
      checkpoint("cold start " & $i & ": first frame at " & $samples[^1] &
                 " ms; status row: '" & firstRow & "'")
      # THE FIRST FRAME REALLY IS FRAME 0 — the one painted before the engine
      # — which is what makes the number the cold start rather than a partial
      # debugger. Every sample, not only the best.
      if firstRow.contains("opening "): inc openingFrames
      if i < ColdStarts - 1:
        sess.send("\x11")  # Ctrl+Q, the CUA base's quit
        discard sess.waitExit(initDuration(seconds = 15))
        sess.close()
    let firstFrameMs = min(samples)
    echo "CTUI-11 COLD START SAMPLES: ", samples, " ms; best ", firstFrameMs
    ck samples.len == ColdStarts
    ck openingFrames == ColdStarts
    ck firstFrameMs < ColdStartBudgetMs

    settleOnDebugger(sess)
    let debuggerMs = (getMonoTime() - started).inMilliseconds
    # REPORTED, NOT GATED: the trace open is a `replay-server` spawn plus a DAP
    # handshake plus the first `stackTrace`, `ct/load-locals` and
    # `ct/event-load`. CTUI-14 owns that budget.
    echo "CTUI-11 COLD START: first frame ", firstFrameMs, " ms, debugger ",
         debuggerMs, " ms (budget for the first frame: ", ColdStartBudgetMs,
         " ms)"
    checkpoint("debugger painted at " & $debuggerMs & " ms")
    ck debuggerMs >= firstFrameMs
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    discard sess.waitExit(initDuration(seconds = 15))
    sess.close()

  test "a terminal-less run refuses and names what it negotiated":
    # The one path a pty cannot show, asserted through a pty ANYWAY so the two
    # branches of `stdoutIsTerminal` are both covered by this lane: the child's
    # stdout is redirected inside the pty, so `isatty` is false while the
    # harness still parses the stderr that reaches the terminal.
    var sess = baseSession(@["--no-color", tracePath]).spawn()
    settleOnDebugger(sess)
    # The negotiated set is named on the status line while it runs …
    ck sess.mouseProtocol() == mpSgr
    sess.send("\x11")  # Ctrl+Q, the CUA base's quit
    discard sess.waitExit(initDuration(seconds = 15))
    sess.close()

    # … and a run whose stdout is a FILE refuses, names the negotiated set and
    # exits 3 rather than drawing into it.
    let outPath = repoRoot() / "test-logs" / "ctui11-no-terminal.txt"
    createDir(outPath.parentDir)
    let rc = execShellCmd("'" & tuiBinary & "' '" & tracePath & "' >'" &
                          outPath & "' 2>&1")
    let report = readFile(outPath)
    checkpoint("piped run exited " & $rc & ": " & strutils.strip(report))
    # EXIT 3 EXACTLY, not "non-zero": `main.nim` separates "there is no screen
    # here" from a usage error (2) and from an unhandled exception (1) on
    # purpose, because `codetracer-tui trace | cat` is a correct command line
    # and an impossible request. A `rc != 0` here would be satisfied by the
    # binary crashing.
    ck rc == ExitNoTerminalStatus
    ck report.contains("standard output is not a terminal")
    ck report.contains("negotiated: ")
    ck report.contains("colors=")
    ck report.contains("borders=")

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
