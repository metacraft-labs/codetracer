## test_image_probe_replies.nim — the graphics probe's EMPIRICAL half, Tier 1.
## The bytes the graphics probe writes, the replies it recognises, and the
## probe itself over a pair of real pipes.
##
## ## What only this file can say
##
## `host/image_probe.nim` is the one module that turns "does the effective path
## pass graphics?" into a `GraphicsProbe` VALUE; the pure resolver in
## `app/theme/image_capability.nim` decides what that value means.
## `app/tests/test_image_capability.nim` sweeps the resolver over constructed
## probes, and `tests/real_terminal/test_real_image_probe.nim` runs the probe
## against a real pty. Neither says, in the fast lane, that the probe writes
## the bytes its doc comments promise, in the order they promise, and reads a
## reply into the fields they promise. Everything here is a plain value or a
## `posix.pipe` pair: no terminal, no child process, no clock.
##
## ## The promises under test, in the subject's own words
##
##   * `graphicsProbeQuery`: "the Kitty graphics query (through tmux's
##     passthrough when the path needs it), then `before` — any further query
##     whose answer should arrive ahead of the fence, e.g. `CSI 16 t` — then
##     the DA1 fence."
##   * `noteProbeReplies`: "A Kitty `OK` sets `kitty` and is itself proof the
##     path round-trips, so it sets `answered` too; the fence sets `answered`
##     and reads DA1's attribute list for Sixel (`4`)." It "Answers whether
##     the DA1 FENCE is in it", for "a whole buffer, or one framed token".
##   * `isFenceToken`: "A primary device attributes report: `CSI ? <params> c`."
##   * `isProbeReplyToken`: "Recognised by the probe's own image id, so it is
##     never confused with a reply to some other image."
##   * `readImageEnv`: "`passthrough` is left `ptUnknown` here … `ptUnknown`
##     is the value that REFUSES tier 0 under tmux, so a caller that skips the
##     spawn gets the safe answer rather than an optimistic one."
##   * `probeGraphics`: "Send the query down `writeFd`, collect whatever comes
##     back on `readFd` until the DA1 fence or the deadline, and report what
##     was SEEN"; and when "The descriptor refused the write. Nothing was
##     measured and nothing is claimed".
##
## ## THE EXPECTED BYTES ARE THE PUBLISHED ONES, WRITTEN HERE
##
## Rule 6 of `docs/tui-testing.md`: no expected value is produced by the code
## under test. The constants below are this file's own reading of three
## outside documents, not copies of the subject's constants:
##
##   * Kitty's graphics protocol documents this exact support query and its
##     answer — `<ESC>_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA<ESC>\` and
##     `<ESC>_Gi=31;OK<ESC>\` — and the advice to send a primary device
##     attributes request behind it, so that a DA1 answer with no query answer
##     means "no graphics":
##     https://sw.kovidgoyal.net/kitty/graphics-protocol/#querying-support-and-available-transmission-mediums
##   * DA1 (`CSI c`), its report (`CSI ? Ps ; … c`) with attribute 4 "Sixel
##     graphics" and attribute 6 "Selective erase", and the neighbouring
##     reports a fence must not be mistaken for — DA2 (`CSI > … c`), DECRQM
##     (`CSI ? Ps ; Pm $ y`), DECXCPR (`CSI ? r ; c R`) — are xterm's control
##     sequences: https://invisible-island.net/xterm/ctlseqs/ctlseqs.html
##     The start-up round (`host/terminal_probe.nim`) asks for exactly those
##     neighbours, so their answers share the probe's input stream.
##   * tmux's passthrough is `DCS tmux ; <payload with every ESC doubled> ST`
##     (tmux(1), `allow-passthrough`; restated in
##     `common/terminal_graphics/emit.tmuxPassthrough`).
##
## ## NO TIMING, BY CONSTRUCTION
##
## `probeGraphics` polls with a deadline. Every pipe this file hands it has its
## scripted reply written AND its write end closed BEFORE the call, so the
## probe stops on the fence or on end-of-file, never on the clock; the timeout
## passed is a ceiling it cannot reach. A probe that kept reading meets EOF,
## not a hang, and the helper that reads a pipe back only ever reads one whose
## write end is already closed.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test` template
## injects into its own scope; inside a `proc` that symbol is invisible, `check`
## takes its `else` branch, and the case still prints `[OK]` while
## `programResult` goes to 1.

import std/[os, posix, strutils, unittest]
import ../../../common/assertion_tally
import ../../../common/terminal_graphics/tiers

import ../host/image_probe

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 101

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  KittyQuery = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\"
    ## Kitty's documented support query, byte for byte: image 31, a 1x1 RGB
    ## image (`s=1,v=1,f=24`), query only (`a=q`), inline data (`t=d`).
  KittyOk = "\x1b_Gi=31;OK\x1b\\"
    ## What a terminal that speaks the protocol answers to it.
  Da1Request = "\x1b[c"
    ## Primary Device Attributes: `CSI c`, its parameter defaulted.
  CellSizeQuery = "\x1b[16t"
    ## `CSI 16 t`, "report character cell size in pixels" — the `before`
    ## that `graphicsProbeQuery`'s own doc comment names.
  CellSizeAnswer = "\x1b[6;20;10t"
    ## Its answer: `CSI 6 ; height ; width t`.
  WrappedKittyQuery =
    "\x1bPtmux;\x1b\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\x1b\\\x1b\\"
    ## `KittyQuery` inside tmux's passthrough: `DCS tmux ;`, then the query
    ## with both of its ESCs doubled, then `ST`.
  SixelDa1 = "\x1b[?62;4;22c"
    ## A VT220-class report (`62`) listing Sixel (4) and ANSI colour (22).
  XtermDa1 = "\x1b[?64;1;2;6;9;15;16;17;18;21;22;28c"
    ## xterm's report as a VT420 (`64`): selective erase (6) and no Sixel.
  Vt500Da1 = "\x1b[?65;1;2;9;42;44;45;46c"
    ## A VT500-class report (`65`) whose list carries 42, 44, 45 and 46: each
    ## contains the digit 4, and none of them IS attribute 4.
  OtherImageOk = "\x1b_Gi=7;OK\x1b\\"
    ## A Kitty OK to a different image.
  NeverReachedMs = 30_000
    ## The probe's timeout in this file. See the header: every scripted path
    ## ends in EOF, so the probe stops on the fence or on EOF long before it.
  ImageVars = ["TMUX", "STY", "TERM_PROGRAM", "LC_TERMINAL",
               "KITTY_WINDOW_ID", "SSH_CONNECTION", "SSH_TTY"]
    ## Every variable `readImageEnv` reads — one per `ImageEnv` string field.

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

proc writeFully(fd: cint; data: string) =
  ## Writes `data` whole. A scripted reply is a few dozen bytes, far below a
  ## pipe's capacity, so this never waits for a reader.
  var done = 0
  while done < data.len:
    let n = posix.write(fd, unsafeAddr data[done], data.len - done)
    if n <= 0:
      raiseOSError(osLastError(), "write() of a scripted reply")
    done += n

proc readToEof(fd: cint): string =
  ## Everything left in a pipe whose write end is ALREADY CLOSED, so this
  ## returns on end-of-file and cannot block.
  var chunk: array[256, char]
  while true:
    let n = posix.read(fd, addr chunk[0], chunk.len)
    if n < 0:
      raiseOSError(osLastError(), "read()")
    if n == 0:
      break
    for i in 0 ..< n:
      result.add chunk[i]

type
  ScriptedPath = object
    ## The two directions of a terminal, as two pipes. The probe writes into
    ## `toTerminal`; `fromTerminal` already holds the terminal's whole scripted
    ## answer and its write end is already closed, so what the probe reads is
    ## that answer and then EOF.
    toTerminal: array[2, cint]
    fromTerminal: array[2, cint]

proc scriptedPath(reply: string): ScriptedPath =
  result.toTerminal = newPipe()
  result.fromTerminal = newPipe()
  writeFully(result.fromTerminal[1], reply)
  closeFd(result.fromTerminal[1])

proc probeEnd(path: ScriptedPath): cint =
  ## The descriptor the probe writes its query to.
  path.toTerminal[1]

proc replyEnd(path: ScriptedPath): cint =
  ## The descriptor the probe reads the replies from.
  path.fromTerminal[0]

proc finish(path: ScriptedPath): tuple[sent, unread: string] =
  ## Close the probe's end and collect what each pipe still holds: the bytes
  ## the probe WROTE, and the scripted reply bytes it did NOT read. Every
  ## descriptor of the path is closed on return.
  closeFd(path.toTerminal[1])
  result.sent = readToEof(path.toTerminal[0])
  closeFd(path.toTerminal[0])
  result.unread = readToEof(path.fromTerminal[0])
  closeFd(path.fromTerminal[0])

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

template ckProbeIs(got, want: GraphicsProbe) =
  ## Every field a probe reports, compared with a value the TEST wrote.
  let seen = got
  let expected = want
  checkpoint("probe saw " & $seen & "; expected " & $expected)
  ck seen.attempted == expected.attempted
  ck seen.answered == expected.answered
  ck seen.kitty == expected.kitty
  ck seen.sixel == expected.sixel

template ckImageEnvIs(got, want: ImageEnv) =
  ## Every field `readImageEnv` fills, compared with a value the TEST wrote.
  let seen = got
  let expected = want
  checkpoint("readImageEnv() = " & $seen & "; expected " & $expected)
  ck seen.tmux == expected.tmux
  ck seen.sty == expected.sty
  ck seen.termProgram == expected.termProgram
  ck seen.lcTerminal == expected.lcTerminal
  ck seen.kittyWindowId == expected.kittyWindowId
  ck seen.sshConnection == expected.sshConnection
  ck seen.sshTty == expected.sshTty
  ck seen.passthrough == expected.passthrough

suite "Tier 1: the graphics probe's bytes and replies":

  test "the probe writes Kitty's query, then `before`, then the DA1 fence":
    # THE ORDER IS THE DIAGNOSIS. The header's argument — "DA1 came back,
    # graphics reply did not" is a measured negative — rests on every answer
    # the probe asked for arriving AHEAD of the fence. A `before` written
    # behind the fence has its answer arrive after the fence has already ended
    # the probe, so the order of the three parts is asserted byte for byte,
    # with a non-empty `before`: an empty one cannot show where it went.
    ck ProbeQuery == KittyQuery
    ck ProbeFence == Da1Request
    let plain = graphicsProbeQuery()
    checkpoint("plain probe: " & escape(plain))
    ck plain == KittyQuery & Da1Request
    let withCell = graphicsProbeQuery(before = CellSizeQuery)
    checkpoint("probe with CSI 16 t: " & escape(withCell))
    ck withCell == KittyQuery & CellSizeQuery & Da1Request
    # Through tmux's passthrough only the GRAPHICS query is wrapped; `before`
    # and the fence travel as they are, in the same order.
    ck graphicsProbeQuery(wrapForTmux = true) == WrappedKittyQuery & Da1Request
    ck graphicsProbeQuery(wrapForTmux = true, before = CellSizeQuery) ==
      WrappedKittyQuery & CellSizeQuery & Da1Request

  test "a Kitty OK answers the probe by itself, and only the fence ends it":
    # The OK "is itself proof the path round-trips", so it sets `answered`
    # WITHOUT the fence: a terminal whose DA1 answer is late or lost has
    # still shown that the path passes graphics, and must not resolve as an
    # unanswered probe.
    # (Every `noteProbeReplies` call in this file is made once, outside `ck`,
    # and its answer asserted afterwards: it mutates the probe.)
    var okFirst = GraphicsProbe(attempted: true)
    let fencedByOk = okFirst.noteProbeReplies(KittyOk)
    ck not fencedByOk
    ck okFirst.kitty
    ck okFirst.answered
    ck not okFirst.sixel
    # The fence behind it, as its own framed token — the way `main.nim`'s lazy
    # probe hands over one token per call. It ends the probe and keeps what
    # the OK established.
    let fencedAfterOk = okFirst.noteProbeReplies(XtermDa1)
    ck fencedAfterOk
    ck okFirst.answered
    ck okFirst.kitty
    ck not okFirst.sixel
    # THE NEGATIVE TWIN, through the same call: an OK to ANOTHER image is not
    # this probe's answer, so it sets neither field and ends nothing.
    var otherImage = GraphicsProbe(attempted: true)
    let fencedByOther = otherImage.noteProbeReplies(OtherImageOk)
    ck not fencedByOther
    ck not otherImage.kitty
    ck not otherImage.answered

  test "the DA1 fence is found wherever it starts, its first byte included":
    # A FRAMED FENCE TOKEN ALWAYS STARTS AT INDEX 0, so a search that accepted
    # the fence only at a later position would miss every fence the terminal
    # front-end hands over, and every probe would resolve as unanswered.
    var framed = GraphicsProbe(attempted: true)
    let framedFenced = framed.noteProbeReplies(XtermDa1)
    ck framedFenced
    ck framed.answered
    ck not framed.kitty
    # …and inside a whole buffer, behind the answers asked for first.
    var buffered = GraphicsProbe(attempted: true)
    let bufferedFenced =
      buffered.noteProbeReplies(KittyOk & CellSizeAnswer & SixelDa1)
    ck bufferedFenced
    ck buffered.answered
    ck buffered.kitty
    ck buffered.sixel
    # NEGATIVE TWINS, through the same call: a report cut before its final
    # `c` is not a fence yet, and an empty read is not one either.
    var cut = GraphicsProbe(attempted: true)
    let cutFenced = cut.noteProbeReplies(XtermDa1[0 ..< XtermDa1.len - 1])
    ck not cutFenced
    ck not cut.answered
    var emptyRead = GraphicsProbe(attempted: true)
    let emptyFenced = emptyRead.noteProbeReplies("")
    ck not emptyFenced
    ck not emptyRead.answered

  test "Sixel is attribute 4 of the DA1 list, and nothing else is":
    # DA1's attribute numbers are xterm's table: 4 is Sixel graphics, 6 is
    # selective erase. A reader testing the wrong number would never select
    # Sixel where a terminal lists it, and would select it on every xterm,
    # which lists 6 — both directions are asserted.
    var sixelTerm = GraphicsProbe(attempted: true)
    let sixelFenced = sixelTerm.noteProbeReplies(SixelDa1)
    ck sixelFenced
    ck sixelTerm.sixel
    # A DA1 list is a claim by whatever answered DA1, never a graphics reply.
    ck not sixelTerm.kitty
    var xtermTerm = GraphicsProbe(attempted: true)
    let xtermFenced = xtermTerm.noteProbeReplies(XtermDa1)
    ck xtermFenced
    ck not xtermTerm.sixel
    # Whole attributes, not digits: 42, 44, 45 and 46 are not 4.
    var vt500Term = GraphicsProbe(attempted: true)
    let vt500Fenced = vt500Term.noteProbeReplies(Vt500Da1)
    ck vt500Fenced
    ck not vt500Term.sixel

  test "only a primary device attributes report is the fence":
    # THE TERMINAL FRONT-END ROUTES TOKENS BY THIS PREDICATE (`main.nim`), and
    # the start-up round's own queries are answered by other `CSI ?` reports
    # in the same stream. A predicate that took any `CSI ?` token for the
    # fence would end the probe on a mode report or a cursor position, before
    # the graphics reply it was waiting for.
    ck isFenceToken(SixelDa1)
    ck isFenceToken(XtermDa1)
    ck not isFenceToken("\x1b[?2026;2$y")    # DECRQM: synchronized output
    ck not isFenceToken("\x1b[?24;80R")      # DECXCPR: a cursor position
    ck not isFenceToken("\x1b[?1u")          # the Kitty keyboard flags
    ck not isFenceToken("\x1b[>41;354;0c")   # DA2: secondary, not primary
    ck not isFenceToken(KittyOk)

  test "only a reply under the probe's own image id is the probe's reply":
    # THE ID IS THE WHOLE RECOGNITION: `ProbeImageId` exists "so the reply can
    # be recognised by its id rather than by position". A reply to any other
    # image must not be routed to the probe as if it were the probe's.
    ck isProbeReplyToken(KittyOk)
    # Any reply to image 31 is the probe's, an error included: this predicate
    # only routes the token, and `noteProbeReplies` decides what it says.
    ck isProbeReplyToken(
      "\x1b_Gi=31;EINVAL:unsupported transmission medium\x1b\\")
    ck not isProbeReplyToken(OtherImageOk)
    # 31 as the prefix of a longer id is another image.
    ck not isProbeReplyToken("\x1b_Gi=310;OK\x1b\\")
    ck not isProbeReplyToken(SixelDa1)

  test "readImageEnv reads each image variable and leaves passthrough unknown":
    # SEVEN DISTINCT VALUES, so a variable read into the wrong field shows as
    # a mismatch rather than as two equal empties.
    withEnvRestored(ImageVars):
      putEnv("TMUX", "/tmp/tmux-1000/default,4242,0")
      putEnv("STY", "4243.pts-1.build-host")
      putEnv("TERM_PROGRAM", "WezTerm")
      putEnv("LC_TERMINAL", "iTerm2")
      putEnv("KITTY_WINDOW_ID", "7")
      putEnv("SSH_CONNECTION", "192.0.2.10 52044 192.0.2.20 22")
      putEnv("SSH_TTY", "/dev/pts/3")
      # `passthrough` stays UNKNOWN EVEN WITH `$TMUX` SET: reading the option
      # costs a `tmux` spawn, which is `readTmuxPassthrough`'s and the
      # caller's to pay, never this function's to assume.
      ckImageEnvIs(readImageEnv(), ImageEnv(
        tmux: "/tmp/tmux-1000/default,4242,0", sty: "4243.pts-1.build-host",
        termProgram: "WezTerm", lcTerminal: "iTerm2", kittyWindowId: "7",
        sshConnection: "192.0.2.10 52044 192.0.2.20 22", sshTty: "/dev/pts/3",
        passthrough: ptUnknown))
      # …and with every variable unset, every field is empty: what was read
      # above came from the environment, not from a default.
      for name in ImageVars:
        delEnv(name)
      ckImageEnvIs(readImageEnv(), ImageEnv(passthrough: ptUnknown))

  test "an unread passthrough refuses tier 0 under tmux, where `on` would not":
    # WHY `ptUnknown` AND NOT `ptOn`: the doc comment's reason, asserted
    # through the resolver it is written for. Under tmux, with a Kitty OK that
    # came back through the pane — the strongest evidence a probe brings —
    # the environment exactly as `readImageEnv` reads it must still refuse
    # tier 0, because nothing has shown that tmux forwards the image.
    withEnvRestored(ImageVars):
      for name in ImageVars:
        delEnv(name)
      putEnv("TMUX", "/tmp/tmux-1000/default,4242,0")
      putEnv("KITTY_WINDOW_ID", "7")
      let env = initTerminalEnv(term = "tmux-256color",
                                colorterm = "truecolor",
                                lang = "en_US.UTF-8",
                                tmux = "/tmp/tmux-1000/default,4242,0")
      let flags = initCapabilityFlags()
      let caps = resolveCapabilities(env, flags)
      let measured = GraphicsProbe(attempted: true, answered: true, kitty: true)
      let asRead = readImageEnv()
      let refused = resolveImageCapability(env, asRead, caps, flags, measured)
      checkpoint("as read: " & describe(refused))
      ck refused.multiplexer == muxTmux
      ck refused.refusal == prMultiplexerUnproven
      ck refused.tier != itProtocol
      ck refused.protocol == ipNone
      # THE POSITIVE TWIN, through the same resolver: the same reading with the
      # option paid for and found `on` is tier 0, so the refusal above is the
      # passthrough field's doing and nothing else's.
      var paidFor = asRead
      paidFor.passthrough = ptOn
      let allowed = resolveImageCapability(env, paidFor, caps, flags, measured)
      checkpoint("with passthrough on: " & describe(allowed))
      ck allowed.refusal == prNone
      ck allowed.tier == itProtocol
      ck allowed.protocol == ipKitty
      ck allowed.wrapForMultiplexer

  test "probeGraphics over two pipes: the query goes down, the replies come up":
    # THE PROBE'S OWN I/O, which no constructed `GraphicsProbe` can stand in
    # for: after a write that succeeded, the replies waiting on the read side
    # are read, and the fields say what they said.
    let kittyPath = scriptedPath(KittyOk & SixelDa1)
    let both = probeGraphics(writeFd = kittyPath.probeEnd,
                             readFd = kittyPath.replyEnd,
                             timeoutMs = NeverReachedMs)
    let kittyIo = kittyPath.finish()
    checkpoint("the probe wrote " & escape(kittyIo.sent))
    ck kittyIo.sent == KittyQuery & Da1Request
    ck kittyIo.unread == ""
    ckProbeIs(both, GraphicsProbe(attempted: true, answered: true,
                                  kitty: true, sixel: true))

    # THE FENCE ALONE: the path is alive and does not pass graphics — the
    # header's measured negative.
    let fencePath = scriptedPath(XtermDa1)
    let fenceOnly = probeGraphics(writeFd = fencePath.probeEnd,
                                  readFd = fencePath.replyEnd,
                                  timeoutMs = NeverReachedMs)
    let fenceIo = fencePath.finish()
    ck fenceIo.unread == ""
    ckProbeIs(fenceOnly, GraphicsProbe(attempted: true, answered: true,
                                       kitty: false, sixel: false))

    # THE OK ALONE, then the far end closes before any fence: the OK is an
    # answer by itself, through the probe as through `noteProbeReplies`.
    let okPath = scriptedPath(KittyOk)
    let okOnly = probeGraphics(writeFd = okPath.probeEnd,
                               readFd = okPath.replyEnd,
                               timeoutMs = NeverReachedMs)
    discard okPath.finish()
    ckProbeIs(okOnly, GraphicsProbe(attempted: true, answered: true,
                                    kitty: true, sixel: false))

    # NOTHING COMES BACK: not answered, the stronger negative — and the twin
    # of every `answered` above, through the same call with the same query
    # written.
    let silentPath = scriptedPath("")
    let silent = probeGraphics(writeFd = silentPath.probeEnd,
                               readFd = silentPath.replyEnd,
                               timeoutMs = NeverReachedMs)
    let silentIo = silentPath.finish()
    ck silentIo.sent == KittyQuery & Da1Request
    ckProbeIs(silent, GraphicsProbe(attempted: true, answered: false,
                                    kitty: false, sixel: false))

    # UNDER TMUX the same probe goes down wrapped: `graphicsProbeQuery`'s one
    # spelling, written by `probeGraphics` too.
    let tmuxPath = scriptedPath(XtermDa1)
    let wrapped = probeGraphics(writeFd = tmuxPath.probeEnd,
                                readFd = tmuxPath.replyEnd,
                                timeoutMs = NeverReachedMs, wrapForTmux = true)
    let tmuxIo = tmuxPath.finish()
    ck tmuxIo.sent == WrappedKittyQuery & Da1Request
    ckProbeIs(wrapped, GraphicsProbe(attempted: true, answered: true,
                                     kitty: false, sixel: false))

  test "a refused write measures nothing and reads nothing":
    # THE OTHER SIDE OF THE WRITE'S GATE. A descriptor that refused the query
    # carried no question to the terminal, so a reply waiting on the read side
    # answers nothing this probe asked: "Nothing was measured and nothing is
    # claimed". `-1` refuses every write (EBADF).
    let path = scriptedPath(SixelDa1)
    let refused = probeGraphics(writeFd = -1, readFd = path.replyEnd,
                                timeoutMs = NeverReachedMs)
    let io = path.finish()
    ckProbeIs(refused, GraphicsProbe(attempted: true, answered: false,
                                     kitty: false, sixel: false))
    # The scripted reply is still in the pipe, byte for byte: the probe never
    # read it. The case above reads replies through the same call and leaves
    # nothing, which makes this a statement about the refused write.
    ck io.unread == SixelDa1

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
