## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI,
## and it is the ONLY part of the TUI outside the Embed SDK facade.
## See `host/native_host.nim`'s header for the full rule, and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that keeps
## `app/` on the other side of it.
##
## host/terminal_driver.nim — CTUI-11. The TTY: termios raw mode, a restore that
## survives a signal, the alternate screen, the read loop and the token framing.
##
## ## Why this file is CTUI-11's and not CTUI-9's
##
## CTUI-9 landed the whole of key DISPATCH — `app/input/keymap.resolve`, the
## four-mode machine, the motions — and declined the driver, on the ground that
## a loop landed then would have had to be reopened here to put capability
## negotiation ahead of its first frame. That is exactly what this module's
## constructor enforces: `newTerminalDriver` takes a resolved
## `TerminalCapabilities` and there is no other way to build one, so no path
## exists on which a frame is painted before the terminal was negotiated with.
##
## ## THE FRAMING IS SHARED WITH THE SNAPSHOT RUNTIME, NOT FORKED FROM IT
##
## `testing/test_app_runtime.nim` has framed input tokens, read bytes with a
## timeout and emitted a frame since CTUI-2, and CTUI-6 taught it whole escape
## sequences so `decodeMouse` could be asserted against real bytes. Those three
## pieces are now HERE, and that module imports them. The direction is forced
## and is worth stating: `tests/test_tui_build_prerequisites.nim` asserts that
## no module under `testing/` appears in `main.nim`'s import closure, so the
## shipped driver could not have imported the runtime — the shared code has to
## live on this side of that line, and the test-only runtime reaches down to it.
##
## Sharing it is not tidiness. The framing is the one piece of this front-end
## that is exercised against a real terminal on every Tier-2 case in the tree,
## and a second copy in the shipped binary would be the copy nothing tested.
##
## ## What `InputFramer` changed, and what it deliberately did not
##
## Byte for byte, `InputFramer` reproduces the runtime's previous behaviour on
## every sequence any suite in this tree sends — including the two the harness
## documentation records as load-bearing:
##
##   * a lone `\x1b` is held (it is a prefix of every escape sequence), and
##     `\x1b\x1b` delivers exactly one `Esc` token: the first `ESC` is the
##     key, and the second is held as the start of whatever comes next — an
##     escape sequence it begins is framed whole, and if nothing continues it
##     within `EscDelayMs` it is dropped (`InputFramer.paired`), so the pair
##     is still one `Esc`;
##   * an unterminated CSI longer than `MaxSequenceBytes` is dropped rather than
##     accumulated forever.
##
## It adds ONE thing: **SS3**. `ESC O P` … `ESC O S` are xterm's F1-F4, they are
## exactly what `TermAssert.sendKey("f1")` writes, §4.2 binds `F1` to the
## command palette, and `keymap.keyName` has decoded them since CTUI-9 — but the
## old framing dropped the `ESC`, delivered `O` and then `P` as two ordinary
## bytes, so `F1` was a binding no terminal could reach. Nothing in this tree
## sent those bytes (checked before the change), so no existing byte stream
## moves.
##
## ## The restore is nim-termctl's, and that is the whole point
##
## `enableRawMode` installs SIGINT/SIGTERM/SIGHUP/SIGQUIT handlers and an
## `atexit` hook on first call, and all of them run one async-signal-safe
## function that leaves the alternate screen, drops mouse reporting, shows the
## cursor and `tcsetattr`s the saved termios back — using only `write(2)` and
## `tcsetattr`, with no allocation. Writing a second one here would be a second
## thing to keep correct, on the path where correctness is hardest to observe.
##
## Note what `cfmakeraw(3)` means for `Ctrl+c`: `ISIG` is cleared, so `0x03`
## arrives as a byte and §4.2's "Quit Debugger — exit CodeTracer TUI session
## CLEANLY" is reachable, instead of the line discipline killing the process
## first. CTUI-9 made the same change to the snapshot runtime for the same
## reason. SIGTERM and SIGHUP — a `kill`, a closed terminal window — are the
## signals the handler still exists for, and they are the ones a restore has to
## survive.

when defined(js):
  {.error: "src/frontend/tui/host is native-only: it owns the tty.".}

import std/[monotimes, os, posix, strutils, termios, times, unicode]

import isonim_tui
import nim_termctl

import ../app/input/modal_state
import ../../../common/key_names
import ../app/theme/degradation
import ../app/views/styled_row
import ../app/views/frame_overlay
import ./capabilities
import ./resize
import ./ssh_tuning

export capabilities, resize
export ssh_tuning

# ---------------------------------------------------------------------------
# Token framing
# ---------------------------------------------------------------------------

const
  Esc* = '\x1b'
  MaxSequenceBytes* = 64
  MaxStringBytes* = 512
    ## An OSC/DCS/APC string longer than this is dropped rather than held: a
    ## reply to this program's queries is a few dozen bytes.
  MaxClipboardReplyBytes* = 4 * 1024 * 1024
    ## PLAT-68: …except an OSC 52 clipboard answer (`ESC ] 52 ;`), which
    ## carries text a user copied. The TUI never asks for one
    ## (Terminal-Adaptation §8: a paste takes the in-app register), but a
    ## terminal can still send one — late, or to a read another program in
    ## the same terminal made — and it is framed whole and dropped, never cut
    ## at `MaxStringBytes` with its tail typed as keys.
    ## A CSI longer than this is not a sequence, it is a stuck terminal or a
    ## paste of binary. Dropped rather than accumulated, so one bad byte cannot
    ## make the front-end stop responding to the keyboard for the rest of the
    ## session.

type
  InputFramer* = object
    ## The byte-to-token state machine, as a value.
    ##
    ## PLAT-46: while `expectStrings` is set — the start-up query round is
    ## outstanding — `ESC ]` (OSC), `ESC P` (DCS) and `ESC _` (APC) begin a
    ## STRING that runs to BEL or ST (`ESC \`) and is delivered as one token,
    ## because that is the shape of a terminal's answer to OSC 11, DECRQSS and
    ## XTGETTCAP. Outside the round such a prefix is HELD (§4.3): when the
    ## next byte begins an answer's shape (`replyStart`) the string is framed
    ## whole and the loop drops it, so a LATE answer is never typed into the
    ## document; any other next byte, or `EscDelayMs` with none, makes it the
    ## old key (the `ESC` dropped, the byte honoured), so an Alt+`]` or
    ## Alt+Shift+`P` typed later is not swallowed either.
    ##
    ## A VALUE AND NOT A LOOP, which is what makes it assertable without a
    ## terminal: `app/input/keymap.keyName` takes a whole token, so the framing
    ## and the decoding are two functions with a string between them rather than
    ## one function with a file descriptor in it.
    pending*: string
    escSinceMs*: int64
      ## When a LONE `ESC` began to be held, on `nowMs`'s clock; `0` when
      ## nothing is. Set by the driver, which owns the clock — `feed` stays a
      ## pure function of the bytes.
    expectStrings*: bool
      ## See above. Set by `TerminalDriver.expectReplies`.
    altChordsAsCsiU*: bool
      ## Set while the Kitty keyboard protocol is on (`applyKeyProtocol`). Its
      ## flag 1 makes the terminal send Alt+<key> — and the Esc key itself —
      ## as `CSI … u`, so `ESC ]`, `ESC P` and `ESC _` can then only begin a
      ## terminal's REPLY, and are framed as one whether or not a query is
      ## outstanding. That is what keeps a LATE answer out of the document: an
      ## answer that arrives after its query's window — measured with an OSC
      ## 52 clipboard answer, which a terminal that asks the user first
      ## (kitty's and Ghostty's defaults) sends seconds later; the TUI itself
      ## no longer reads the clipboard (Terminal-Adaptation §8) — was, before
      ## this, outside the reply window, typed as text.
    unsolicited*: bool
      ## The string being framed began OUTSIDE the reply window (§4.3): an
      ## `ESC ]` / `ESC P` / `ESC _` whose next byte begins a reply's shape
      ## (`replyStart`). It is framed to its terminator like any reply, and
      ## the caller drops it (`isStringToken`): a terminal's late or
      ## unsolicited answer is never typed into the document.
    extra*: string
      ## A second token completed by the same byte: an `ESC ]` / `ESC P` /
      ## `ESC _` held to see whether a reply follows, and broken by a byte
      ## that begins none, is the old Alt key AND that byte. The caller
      ## queues it right after the returned token (`takeExtra`).
    paired*: bool
      ## The held lone `ESC` is the SECOND of an `ESC ESC` pair, whose first
      ## was already delivered as the `Esc` key. It begins the next escape
      ## sequence if one follows (`ESC ESC O P` is `Esc` and then `F1` — an
      ## `Esc` key the loop had not read yet when the next key's sequence
      ## arrived, which a loaded machine makes routine); any other byte is
      ## honoured on its own; and on its own it is dropped once `EscDelayMs`
      ## passes, so `ESC ESC` is still exactly one `Esc`. Until 2026-10-27
      ## the second `ESC` was consumed as the pair's token, and the `O P` of
      ## an `F1` behind it reached the document as text.
    droppedPresses*: int
      ## Escape PRESSES the framing dropped as keys: a pair's second `ESC`
      ## followed by a byte that is honoured on its own (`ESC ESC j` is `Esc`
      ## and then `j`). Not keys, but the plugins' recovery chord counts
      ## presses; the driver hands each to its caller as `dekEscapePress`.
      ## `reset` keeps them: they are owed to the caller, not part of the
      ## sequence being assembled.

const
  EscDelayMs* = 50'i64
    ## How long a lone `ESC` waits for the rest of an escape sequence before it
    ## is the `Esc` KEY. Neovim's `ttimeoutlen` default, and the reason there
    ## has to be one at all: a terminal sends the Esc key as the single byte
    ## that also begins every escape sequence, so only TIME tells them apart.
    ## A sequence's bytes arrive in one write, microseconds apart; a human's
    ## next key does not arrive within fifty milliseconds of the last.
    ##
    ## Until 2026-09-23 there was no delay: a lone `ESC` was held until the
    ## NEXT byte, and a next byte that did not continue a sequence dropped it —
    ## so under the Vim and Kakoune keymaps a single `Esc` never left insert
    ## mode in a real terminal, and the following key was typed as text.
    ## Found by PLAT-28's pty case; every earlier pty suite sent `\x1b\x1b`,
    ## which the framing turns into one `Esc` and which no keyboard sends.

proc initInputFramer*(): InputFramer =
  InputFramer(pending: "", escSinceMs: 0, expectStrings: false,
              altChordsAsCsiU: false)

proc reset*(f: var InputFramer) =
  ## Forget the sequence being assembled. `expectStrings` is the DRIVER's
  ## state, not the sequence's, and survives.
  f.pending = ""
  f.escSinceMs = 0
  f.paired = false
  f.unsolicited = false

proc holdsLoneEsc*(f: InputFramer): bool =
  f.pending.len == 1 and f.pending[0] == '\x1b'

proc holdsStringIntro*(f: InputFramer): bool =
  ## An `ESC ]` / `ESC P` / `ESC _` held outside the reply window, waiting
  ## for the byte that says whether a reply follows (§4.3).
  f.pending.len == 2 and f.pending[0] == '\x1b' and
    f.pending[1] in {']', 'P', '_'} and
    not (f.expectStrings or f.altChordsAsCsiU)

proc holdsEscPrefix*(f: InputFramer): bool =
  ## Something the framer resolves by TIME: a lone `ESC`, or a string
  ## introducer outside the reply window.
  f.holdsLoneEsc or f.holdsStringIntro

proc escDue*(f: InputFramer; nowMs: int64): bool =
  ## Whether a held lone `ESC` (or string introducer) has waited out
  ## `EscDelayMs` and is the key.
  f.holdsEscPrefix and nowMs - f.escSinceMs >= EscDelayMs

proc introKey*(f: InputFramer): string =
  ## What a held string introducer is when nothing followed it: the byte
  ## alone, as this framer has always delivered `ESC ]`, `ESC P` and `ESC _`
  ## outside the reply window.
  $f.pending[1]

proc replyStart*(intro, b: char): bool =
  ## Whether `b`, right after `ESC <intro>`, begins one of the answers a
  ## terminal sends: DECRQSS / XTGETTCAP (`DCS 1 $ r`, `DCS 0 + r` …),
  ## XTVERSION (`DCS > |`), DECRPTUI (`DCS ! |`); an OSC answer (`OSC 11 ;`,
  ## `OSC 52 ;`, `OSC 22 ;` — a digit); a Kitty graphics answer (`APC G`).
  case intro
  of 'P': b in {'0', '1', '>', '!'}
  of ']': b in {'0' .. '9'}
  of '_': b == 'G'
  else: false

proc isStringToken*(token: string): bool =
  ## A whole OSC / DCS / APC string, as `feed` frames one: a terminal's
  ## answer, never a key.
  token.len > 2 and token[0] == '\x1b' and token[1] in {']', 'P', '_'}

proc isCsiFinal*(c: char): bool =
  ## Whether `c` terminates a CSI sequence: ECMA-48's final-byte range
  ## 0x40-0x7E. Parameter bytes are 0x30-0x3F and intermediates 0x20-0x2F, so
  ## `ESC [ < 0 ; 12 ; 5 M` ends at `M` and `ESC [ 21 ~` at `~`.
  c >= '\x40' and c <= '\x7e'

proc feed*(f: var InputFramer; b: char): (bool, string) =
  ## One byte in; a complete token out, or `(false, "")` while one is still
  ## being assembled.
  ##
  ## The three shapes are xterm's own: a bare byte, `ESC [ … <final>` (CSI) and
  ## `ESC O <x>` (SS3). Everything else that starts with `ESC` is resolved the
  ## way the snapshot runtime has always resolved it — the escape is dropped and
  ## the byte that broke the prefix is honoured on its own, which is what makes
  ## `\x1b\x1b` deliver exactly one `Esc`.
  if f.pending.len == 0:
    if b != Esc:
      return (true, $b)
    f.pending = $Esc
    return (false, "")

  f.pending.add b
  if f.pending.len == 3 and f.pending[1] in {']', 'P', '_'} and
     not (f.expectStrings or f.altChordsAsCsiU or f.unsolicited):
    # §4.3: OUTSIDE THE REPLY WINDOW the introducer was held to see what
    # follows. A byte that begins a reply's shape makes it a string — a late
    # or unsolicited answer, framed whole and dropped by the caller, never
    # typed. Any other byte: the introducer is the old key (the byte alone),
    # and this byte is framed after it.
    if replyStart(f.pending[1], b):
      f.unsolicited = true
      return (false, "")
    let intro = $f.pending[1]
    f.reset()
    let (complete, token) = f.feed(b)
    if complete:
      f.extra = token
    return (true, intro)
  if f.pending.len > 2 and f.pending[1] in {']', 'P', '_'}:
    # A STRING (reachable while `expectStrings` or `altChordsAsCsiU`, or
    # outside them once a reply's shape began — `unsolicited`): BEL or ST
    # ends it.
    if b == '\x07' or (b == '\\' and f.pending[^2] == Esc):
      let token = f.pending
      f.reset()
      return (true, token)
    let limit = if f.pending.startsWith("\e]52;"): MaxClipboardReplyBytes
                else: MaxStringBytes
    if f.pending.len > limit:
      f.reset()
    return (false, "")
  if f.pending.len == 2:
    case b
    of '[', 'O':
      # A CSI or an SS3 is starting; keep accumulating.
      return (false, "")
    of ']', 'P', '_':
      # Inside the reply window a string begins here. Outside it the
      # introducer is HELD: the next byte, or `EscDelayMs` with none, says
      # whether it begins a late answer or is the key (§4.3).
      return (false, "")
    else:
      if b == Esc:
        # `ESC ESC`: the first is the `Esc` key, now; the second is held as
        # the start of whatever comes next (`paired`).
        f.pending = $Esc
        f.escSinceMs = 0
        f.paired = true
        return (true, $Esc)
      if f.paired:
        if b < ' ' or b == '\x7f':
          # The pair's second `ESC` and a control byte or DEL: the Alt chord
          # a lone `ESC` and that byte frame as (below). `Esc`, then
          # Ctrl+Alt+K (`ESC 0x0b`), typed while the loop was busy, reach
          # the kernel as `ESC ESC 0x0b`; dropping the second `ESC` turned
          # the chord into Ctrl+K.
          let alt = Esc & $b
          f.reset()
          return (true, alt)
        # The pair's second `ESC`, continued by no escape sequence and a
        # printable byte: the byte on its own, as `ESC ESC <char>` has always
        # been read (`Esc` then `j`, not Alt+J). The `ESC` was still a press.
        let broke = $b
        f.reset()
        inc f.droppedPresses
        return (true, broke)
      # ALT + A PRINTABLE CHARACTER: `ESC <char>` in one burst is what a
      # terminal sends for Alt+<char> (Meta sends an ESC prefix), and it is
      # framed as ONE token so the key can be named (`key_names.keyName`:
      # `Alt+t`, the desktop's "Add tracepoint" chord on the read-only
      # editor's caret). The runtime takes the Alt chords it binds and treats
      # every other one as the character alone (`runtime.handleToken`), which
      # is what this framer delivered before it framed Alt at all — so a `q`
      # after a stray escape still quits.
      #
      # The same holds for `ESC` + a C0 control byte or DEL: Ctrl+Alt+<letter>
      # (`ESC 0x01`), Alt+Backspace (`ESC 0x7f`), Alt+Enter (`ESC CR`). Only
      # `ESC ESC` keeps the old reading — one `Esc` — because a second `ESC`
      # is the start of whatever comes next, not a modifier on it (above).
      if (b >= ' ' and b <= '~') or b == '\x7f' or b < ' ':
        let alt = Esc & $b
        f.reset()
        return (true, alt)
      # NOT AN ESCAPE SEQUENCE. Drop the `ESC` and honour the byte that broke
      # it, exactly as the runtime always has.
      let broke = $b
      f.reset()
      return (true, broke)

  if f.pending[1] == 'O':
    # `ESC O <x>` — three bytes, no parameters. xterm's PC-style function keys
    # F1-F4 (https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).
    let token = f.pending
    f.reset()
    return (true, token)

  # A CSI. Parameters and intermediates accumulate; the final byte ends it.
  if f.pending.len > MaxSequenceBytes:
    f.reset()
    return (false, "")
  if isCsiFinal(b):
    let token = f.pending
    f.reset()
    return (true, token)
  (false, "")

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

const
  ReadTimeout* = -1
  ReadEof* = -2
  ReadWoke* = -3
    ## `wakeFd` became readable. Returned rather than handled here so the
    ## caller — which owns the `ResizeWatcher` — is the one that drains the
    ## self-pipe, and so "a signal arrived" and "a byte arrived" are two
    ## different answers rather than one timeout.

proc readByteWithTimeout*(timeoutMs: int; fd: cint = STDIN_FILENO;
                          wakeFd: cint = -1; auxWakeFd: cint = -1;
                          extraWakeFds: openArray[cint] = []): int =
  ## One byte from `fd`, or `ReadTimeout` / `ReadEof` / `ReadWoke`.
  ##
  ## `wakeFd` is `host/resize.resizeWakeFd()` — the read end of the SIGWINCH
  ## self-pipe. Selecting on it rather than polling on the timeout is what keeps
  ## a reflow's latency the kernel's rather than this loop's: with a 100 ms poll
  ## every measured resize would carry up to 100 ms of this function in it, and
  ## CTUI-14's budget for the whole reflow is 20.
  var rs: TFdSet
  FD_ZERO(rs)
  # `fd` < 0: wait on the wakes alone (`TerminalDriver.takeByte` waiting on
  # its input reader's pipe as one of them).
  if fd >= 0:
    FD_SET(fd, rs)
  var maxFd = fd
  if wakeFd >= 0:
    FD_SET(wakeFd, rs)
    if wakeFd > maxFd: maxFd = wakeFd
  if auxWakeFd >= 0:
    FD_SET(auxWakeFd, rs)
    if auxWakeFd > maxFd: maxFd = auxWakeFd
  # The plugin processes' output (`TerminalDriver.extraWakeFds`): readable
  # means the loop has a frame to read, so it turns now (`ReadWoke`).
  for extra in extraWakeFds:
    if extra >= 0 and extra < FD_SETSIZE:
      FD_SET(extra, rs)
      if extra > maxFd: maxFd = extra
  var tv: Timeval
  tv.tv_sec = posix.Time(timeoutMs div 1000)
  tv.tv_usec = posix.Suseconds((timeoutMs mod 1000) * 1000)
  let ready = posix.select(maxFd + 1, addr rs, nil, nil, addr tv)
  if ready <= 0: return ReadTimeout
  if fd < 0: return ReadWoke
  if wakeFd >= 0 and FD_ISSET(wakeFd, rs) != 0 and FD_ISSET(fd, rs) == 0:
    return ReadWoke
  if FD_ISSET(fd, rs) == 0: return ReadWoke
  var b: char
  let got = posix.read(fd, addr b, 1)
  if got == 0: return ReadEof
  if got < 0: return ReadTimeout
  int(ord(b))

# ---------------------------------------------------------------------------
# Frame bytes
# ---------------------------------------------------------------------------
#
# `ClearScreenBytes`, `SynchronizedOpenBytes`, `SynchronizedCloseBytes`,
# `bracketFrame`, `frameBytes` and `writeAll` MOVED TO `host/ssh_tuning.nim` in
# CTUI-14, and are re-exported above. They went because they are the emission
# and CTUI-14 gave the emission a policy — a full frame and a diffed frame are
# two answers to one question, and a module that owned only the first would
# have owned a third of it. Nothing about them changed, so
# `test_real_capability_negotiation.nim`'s DEC 2026 pairing gate and
# `test_real_call_stack.nim`'s hyperlink identity assertion resolve and read
# exactly as they did.

const
  MotionTrackingOnBytes* = "\x1b[?1003h"
  MotionTrackingOffBytes = "\x1b[?1003l"
    ## ANY-EVENT tracking (`?1003`) since PLAT-48; button-event tracking
    ## (`?1002`) before it. A motion report with a button held drives a
    ## drag (PLAT-47); one with no button lets the top bar's controls show
    ## their tooltip and key on hover (`runtime.routeTopBarMouse`), and is
    ## otherwise dropped without a repaint.

# ---------------------------------------------------------------------------
# Focus reporting (DECSET 1004)
# ---------------------------------------------------------------------------
#
# THE TERMINAL'S EQUIVALENT OF THE DESKTOP'S WINDOW `focus` EVENT. The
# desktop's VCS panel re-reads the repository every `refreshIntervalMs` AND
# whenever its window regains focus (`ui/vcs.nim` `startFileWatching`,
# VCS-Panel.md's auto-refresh), so returning to CodeTracer after committing in
# another program shows the commit at once. A terminal program learns the same
# thing only by asking: with DECSET 1004 set, xterm and every terminal that
# follows it (VTE, kitty, WezTerm, iTerm2, foot, Alacritty, Windows Terminal,
# and tmux with `focus-events on`) writes `CSI I` when the terminal window
# gains focus and `CSI O` when it loses it.
# https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h3-FocusIn_FocusOut
#
# Requested WHENEVER THE TERMINAL IS OURS, not with the mouse: focus says
# nothing about a pointer, and `--no-mouse` (the user keeping the terminal's
# own selection) must not also cost them the refresh on return. A terminal
# that does not implement mode 1004 ignores the request, as it does every
# private mode it does not know, and simply never sends the reports.

const
  FocusInToken* = "\e[I"
    ## `CSI I`: the terminal window gained focus.
  FocusOutToken* = "\e[O"
    ## `CSI O`: the terminal window lost focus.

type
  FocusReport* = enum
    ## What one framed input token says about the terminal's focus.
    frNone = "none"
      ## Not a focus report: a key, a mouse report, a reply.
    frGained = "gained"
    frLost = "lost"

func focusReportOf*(token: string): FocusReport =
  ## Whether `token` — ONE COMPLETE TOKEN as `InputFramer.feed` delivers it —
  ## is a focus report.
  ##
  ## AN EXACT MATCH ON THE WHOLE TOKEN, and that is what keeps a report from
  ## ever being a key and a key from ever being a report. The framer delivers
  ## `ESC [ I` as one CSI token (`I` is a CSI final byte), and the keys that
  ## look like it are different tokens: `Esc` then `I` is either `ESC I` in
  ## one burst (Alt+Shift+I, framed as two bytes) or a lone `ESC` and then a
  ## separate `I`. A CSI with parameters (`CSI 1 ; 5 I`) is not a focus report
  ## either — xterm sends none — and stays whatever the key decoder makes of
  ## it.
  ##
  ## ONE KEY SEQUENCE DOES FRAME AS A REPORT: `Alt+[` (`ESC [` in one burst)
  ## followed, at any later moment, by `Shift+I` or `Shift+O`. The framer holds
  ## an unfinished `ESC [` until a final byte arrives (only a LONE `ESC` times
  ## out, `EscDelayMs`), so the two keys become `ESC [ I`. Before focus
  ## reporting that token named no key (`keyName` answers "") and the `I` was
  ## dropped; now it is one focus event, which costs a repository re-read and
  ## nothing else. Nothing is bound to `Alt+[`, and the swallowed key is the
  ## framer's existing behaviour, not this decoder's.
  if token == FocusInToken: frGained
  elif token == FocusOutToken: frLost
  else: frNone

template frameNodeIds(body: untyped) =
  ## A frame's nodes take ids from 1 (`resetNodeIds`, so ids stay bounded
  ## across a long session) — and the counter is put BACK afterwards, so a
  ## node a LONG-LIVED tree creates later (the focus tree's editor, overlay
  ## and field nodes, `input/motions`) never gets an id one of that tree's
  ## own nodes already holds. PLAT-68 found the collision: the focus moved
  ## from pane to pane with every key once a frame had reset the counter.
  let kept = nextTerminalNodeId
  resetNodeIds()
  try:
    body
  finally:
    nextTerminalNodeId = kept

proc composite*(rows: seq[StyledRow]; cols, height: int;
                ambiguous = awNarrow): ScreenBuffer =
  ## One frame's component tree, laid out and composited into a screen buffer.
  ##
  ## The three production types — `TerminalRenderer`, `newHeadlessDriver`,
  ## `newCompositor` — rather than `isonim_tui`'s `TerminalTestHarness`, which is
  ## exactly those three in a bundle plus a `TestClock`, a `Pilot` and an event
  ## log. A shipped binary has no business carrying a virtual clock, and the
  ## bytes are identical because the compositing path is the same one.
  ##
  ## A FRESH RENDERER, DRIVER AND COMPOSITOR PER FRAME. `test_app_runtime`
  ## records why: the driver's buffer is the diff base, so remounting onto the
  ## old one emits a delta, and this front-end's frame barrier needs a whole
  ## frame. `resetNodeIds` keeps node ids bounded across a long session rather
  ## than letting them climb with the frame count (`frameNodeIds`).
  frameNodeIds:
    let renderer = TerminalRenderer()
    let driver = newHeadlessDriver(cols, height)
    # PLAT-71: the compositor lays the frame out under the SAME width policy
    # the panes were painted under (Terminal-Adaptation §6.6).
    let comp = newCompositor(cols, height, ambiguous)
    comp.paint(styledRowsTree(renderer, rows), driver)
    result = driver.buffer

proc composite*(rows: seq[StyledRow]; cols, height: int;
                overlays: seq[FrameOverlay];
                caps: TerminalCapabilities): ScreenBuffer =
  ## `composite`, with the frame's overlays applied OVER the composited rows
  ## (PLAT-47): a drop tint re-colours cells without replacing a glyph, and
  ## the ghost label is drawn above the tint. With no overlays this is the
  ## same call, byte for byte.
  let ambiguous = if caps.ambiguousWide: awWide else: awNarrow
  if overlays.len == 0:
    return composite(rows, cols, height, ambiguous)
  frameNodeIds:
    let renderer = TerminalRenderer()
    let driver = newHeadlessDriver(cols, height)
    let comp = newCompositor(cols, height, ambiguous)
    let tree = styledRowsTree(renderer, rows)
    for node in overlayNodes(renderer, overlays, caps):
      renderer.appendChild(tree, node)
    comp.paint(tree, driver)
    result = driver.buffer

proc plainScreen*(buf: ScreenBuffer): string =
  ## A composited screen as PLAIN TEXT: one line per row, trailing blanks
  ## trimmed, no escape sequences at all.
  ##
  ## For `--headless`, whose entire output contract is "something a
  ## CI job can `grep`". Deliberately NOT `encodeAnsi`: a pipeline that has to
  ## strip SGR before it can match is a pipeline that will match the wrong
  ## thing on the day a colour changes.
  ##
  ## A zero rune is a cell nothing was written to, and a wide glyph's
  ## continuation cell has `width == 0` — emitting either would put a NUL or a
  ## duplicated half-glyph into the text, so the first becomes a space and the
  ## second is skipped.
  var lines: seq[string] = @[]
  for r in 0 ..< buf.rowsCount:
    var line = ""
    for cell in buf.rows[r].cells:
      if cell.width == 0:
        continue
      line.add cellText(cell)
    # `strutils.strip` EXPLICITLY. `std/unicode` is imported here for `toUTF8`
    # and exports a `strip` of its own that leaves an all-whitespace string
    # UNCHANGED (nim 2.2.8) — recorded in `docs/tui-testing.md` as a trap this
    # tree has already been bitten by. A blank row is the common case here, so
    # the wrong overload would put `cols` spaces on every empty line.
    lines.add strutils.strip(line, leading = false, trailing = true)
  lines.join("\n")

proc plainFrame*(caps: TerminalCapabilities; rows: seq[StyledRow];
                 cols, height: int): string =
  ## The same composited frame `paint` writes to a tty, read as PLAIN TEXT.
  ##
  ## `--headless`'s whole output. It is here rather than in `host/headless.nim`
  ## because `degradeRows` and `composite` are called from this module and
  ## nowhere else, so there is exactly one thing in this front-end that turns a
  ## pane tree into a screen — a headless render and a terminal render cannot
  ## drift apart into two renderers.
  plainScreen(composite(degradeRows(rows, caps), cols, height))

# ---------------------------------------------------------------------------
# The driver
# ---------------------------------------------------------------------------

type
  DriverEventKind* = enum
    ## What the loop woke up for. Five answers rather than one, because
    ## "nothing happened", "the window changed" and "the terminal went away" have
    ## completely different consequences and folding any two of them into a
    ## timeout is how a closed terminal becomes an idle spin.
    dekToken = "token"
    dekResize = "resize"
    dekIdle = "idle"
    dekEof = "eof"
    dekEscapePress = "escape-press"
      ## An `Escape` PRESS that is not a key: the second `ESC` of a pair read
      ## in one burst, which the framer drops because `ESC ESC` is one `Esc`
      ## (`InputFramer.paired`). Three Escapes a user presses while the loop
      ## is busy reach the kernel's buffer together and frame as two keys;
      ## the plugins' recovery chord (Extensibility-Model §11.7.6) counts
      ## presses, so this event lets it count the third. Nothing else sees it:
      ## no keymap, no journal, no prompt.
    dekFocus = "focus"
      ## The terminal window gained or lost focus (DECSET 1004's `CSI I` /
      ## `CSI O`, see `focusReportOf`). AN EVENT OF ITS OWN AND NOT A TOKEN,
      ## so a focus report can never reach the keymap, the key journal or an
      ## open prompt: the loop decides what focus means (the VCS pane's
      ## re-read on return), and nothing downstream has to know the bytes.

  DriverEvent* = object
    kind*: DriverEventKind
    token*: string
      ## One complete input token on `dekToken`: a byte, or a whole escape
      ## sequence. Exactly what `app/input/keymap.keyName` and
      ## `app/input/mouse.decodeMouse` are written to take. On `dekFocus`, the
      ## report's own bytes, for a trace.
    focused*: bool
      ## On `dekFocus`: `true` when the window GAINED focus.
    size*: TerminalSize
      ## The NEW geometry on `dekResize`, read back from `ioctl(TIOCGWINSZ)`.

  InputReaderArgs = tuple[src, dst, ctl: cint]

  TerminalDriver* = ref object
    ## The terminal, claimed.
    caps*: TerminalCapabilities
      ## RESOLVED BEFORE THIS OBJECT EXISTS. There is no setter and no default:
      ## `newTerminalDriver` takes it, which is the structural form of CTUI-11's
      ## "capabilities resolve before first paint".
    inFd*: cint
    outFd*: cint
    watcher*: ResizeWatcher
      ## CTUI-3's SIGWINCH self-pipe and the two reactive size signals.
    framer*: InputFramer
    auxWakeFd*: cint
      ## PLAT-29. A second self-pipe the loop wakes on: the highlight worker
      ## writes a byte when a parse is ready, so the answer is drawn when it
      ## arrives rather than on the next `IdlePollMs` tick. `-1` for none.
      ## Readable ⇒ `nextEvent` answers `dekIdle`; draining it is its
      ## owner's job (`host/highlight_worker.drain`).
    inBytes: string
      ## Input read off `inFd` ahead of the framer (`fillInput`), oldest
      ## first from `inHead`, each with the moment it was read (`inStamps`).
    inStamps: seq[int64]
    inHead: int
    inEof: bool
      ## `inFd` reached end-of-file while filling: `takeByte` answers
      ## `ReadEof` once the bytes before it are taken.
    reader: Thread[InputReaderArgs]
      ## THE INPUT READER (`inputReaderLoop`): a thread blocked on `inFd` that
      ## stamps each read the moment the bytes arrive and hands them to the
      ## loop through a pipe of its own, so a key's stamp is when it ARRIVED,
      ## not when the loop next turned. Started on the first read
      ## (`ensureReader`).
    readerStarted: bool
    readerOut: cint
      ## The read end of the reader's pipe, which the loop waits on instead of
      ## `inFd`; -1 before the reader starts.
    readerCtl: cint
      ## The write end of the reader's control pipe: closed to end it.
    readerRaw: string
      ## Records read off `readerOut` that are not yet whole.
    lastByteMs*: int64
      ## When the byte `takeByte` last answered was READ, on `nowMs`'s clock.
      ## The loop reads everything pending on each turn (`fillInput`), so
      ## keys that reached the terminal together carry one stamp however
      ## slowly the loop then handles them: the plugins' recovery chord is
      ## timed on it (Extensibility-Model §11.7.6), not on handling.
    extraWakeFds*: proc(): seq[cint]
      ## More descriptors that wake the wait: the plugin processes' output
      ## (Extensibility-Model §11.4, `Supervisor.wakeFds`), so a plugin's
      ## `hello` or acknowledgement is read when it arrives, not when the
      ## loop next turns. Nil: none.
    buffered*: seq[string]
      ## Complete input tokens framed while the input loop was NOT running.
      ##
      ## CTUI-14. The handshake's escape hatch (`absorbInterruptByte`) reads
      ## the user's bytes off the same fd `nextEvent` reads, and a byte read
      ## there and dropped would be a keystroke the front-end lost. So every
      ## byte it takes is framed and queued here, and `nextEvent` empties this
      ## before it goes back to the kernel — which is what makes the hatch
      ## LOSSLESS rather than merely responsive.
    emitter*: FrameEmitter
      ## CTUI-14's `host/ssh_tuning.nim`: what actually goes down the wire, and
      ## the memory of what the terminal is already showing.
      ##
      ## The driver owns a file descriptor and this owns the answer to "what is
      ## the least I have to say" — which is why every assertion about the
      ## second one is in the fast lane with no pty in sight.
    coalescer*: WriteCoalescer
      ## Whether the frame the application just produced has to go out NOW. The
      ## caller answers `morePending`; see `ssh_tuning.hold` for why that
      ## parameter, and not a clock, is what keeps p50 input latency unmoved.
    framesPainted*: int
    bytesEmitted*: int
      ## Counters, for the status line and for a benchmark. Not decoration: a
      ## repaint budget that could only be measured by reading a pty would be
      ## a budget nothing in the fast lane could assert.
    started: bool
    rawMode: RawMode
    altScreen: AltScreen
    mouseCapture: MouseCapture
    mouseOwned: bool
    pixelMouseOwned: bool
      ## PLAT-51: `?1016h` was sent (`enablePixelMouse`).
    graphemeOwned: bool
      ## PLAT-71: `?2027h` was sent — the terminal recognised grapheme
      ## clustering and had it off (Terminal-Adaptation §4.3).
    altOwned: bool
    rawOwned: bool
    keyReporting: KeyReporting
      ## PLAT-68: the extended key reporting `caps.keyProtocol` negotiated,
      ## enabled on the alternate screen; `nim-termctl` undoes it on every
      ## exit path (`stop`, a signal, `atexit`).
    pointer*: PointerEmitter
      ## Pointer-Affordances §5.3: what the terminal was told about the pointer.
    keyProtocolHeld*: bool
      ## Extended key reporting waits while a reply is still to come THROUGH
      ## tmux: the outer terminal's answer to the wrapped OSC 22 query reaches
      ## the pane as input that tmux re-reads as keys, and once the pane has
      ## asked for `modifyOtherKeys` (tmux's `extended-keys`), tmux re-encodes
      ## the answer's `ESC ]` as Alt+`]` (`CSI 27 ; 3 ; 93 ~`) and the reply is
      ## lost. Measured on tmux 3.6a in kitty 0.44.0 (2026-11-12). Set and
      ## released by the negotiation (`holdKeyProtocol`).
    focusReporting: FocusReporting
      ## DECSET 1004, asked for by `start` whenever the terminal is ours (see
      ## "Focus reporting" above). `nim-termctl`'s, like the mouse and key
      ## modes, so the async-signal-safe restore a SIGTERM or SIGHUP runs
      ## sends `CSI ? 1004 l` too: a shell left with focus reporting on
      ## prints `^[[I` / `^[[O` every time the user switches windows.

proc newTerminalDriver*(caps: TerminalCapabilities;
                        inFd: cint = STDIN_FILENO;
                        outFd: cint = STDOUT_FILENO): TerminalDriver =
  ## A driver over a negotiated terminal. Touches no OS state — `start` does
  ## that — so constructing one is as passive as constructing a `TuiApp`.
  TerminalDriver(caps: caps, inFd: inFd, outFd: outFd, watcher: nil,
                 framer: initInputFramer(), buffered: @[], auxWakeFd: -1,
                 readerOut: -1, readerCtl: -1,
                 emitter: newFrameEmitter(caps),
                 coalescer: initWriteCoalescer(),
                 framesPainted: 0, bytesEmitted: 0,
                 started: false, mouseOwned: false, altOwned: false,
                 rawOwned: false)

proc eraseByte*(d: TerminalDriver): char =
  ## The byte this terminal sends for Backspace — termios `VERASE`, as the
  ## driver saved it before raw mode — which `key_names.keyName` needs to tell
  ## Backspace from Ctrl+Backspace. xterm's `0x7f` when there is no tty.
  if d.rawOwned:
    let b = char(d.rawMode.saved.c_cc[VERASE])
    if b in {'\x7f', '\b'}: return b
  '\x7f'

proc applyKeyProtocol(d: TerminalDriver) =
  ## Bring the terminal's key reporting to `caps.keyProtocol`, on a started
  ## driver: undo what is on if it differs, then ask for what was negotiated.
  ## Legacy asks for nothing. Nothing changes while `keyProtocolHeld`.
  if not d.started or not d.altOwned or d.keyProtocolHeld:
    return
  let want = case d.caps.keyProtocol
             of kpKitty: 1
             of kpModifyOtherKeys: 2
             of kpLegacy, kpNative: 0
  let have = if not d.keyReporting.active: 0
             elif d.keyReporting.mode == krmKitty: 1
             else: 2
  d.framer.altChordsAsCsiU = want == 1
  if want == have:
    return
  if d.keyReporting.active:
    disableKeyReporting(d.keyReporting)
  case want
  of 1: d.keyReporting = enableKeyReporting(krmKitty, d.outFd)
  of 2: d.keyReporting = enableKeyReporting(krmModifyOtherKeys, d.outFd)
  else: discard

proc holdKeyProtocol*(d: TerminalDriver; held: bool) =
  ## Hold extended key reporting back while a wrapped reply is outstanding
  ## (`keyProtocolHeld`); releasing it applies what was negotiated.
  if d.keyProtocolHeld == held:
    return
  d.keyProtocolHeld = held
  if held:
    # Already on (`:terminal-info`'s `r` asks again mid-session): off until
    # the reply has come through.
    if d.keyReporting.active:
      disableKeyReporting(d.keyReporting)
      d.framer.altChordsAsCsiU = false
  else:
    d.applyKeyProtocol()

proc restoreUnion*(d: TerminalDriver): string =
  ## PLAT-71 (Terminal-Adaptation §4.8 rule 3): the resets of every mode this
  ## driver set beyond `nim-termctl`'s own — grapheme clustering, synchronized
  ## output, pixel and any-motion mouse — in the order the spec gives. ONE
  ## buffer, registered with `nim-termctl`'s async-signal-safe restore
  ## (`setExtraRestore`) and written by `stop`, so no exit path can miss one.
  result = ""
  if d.started:
    # The cursor's SHAPE goes back to the terminal's default (DECSCUSR 0):
    # every frame sets one (the modes', the editor's caret), and a shell left
    # with a blinking bar is a shell this process changed.
    result.add CursorShapeRestoreBytes
  if d.graphemeOwned:
    result.add "\x1b[?2027l"
  if d.started:
    result.add "\x1b[?2026l"
  if d.pixelMouseOwned:
    result.add "\x1b[?1016l"
  # Pointer-Affordances §5.4: on the alternate screen, like the keyboard pop.
  result.add d.pointer.restoreBytes
  if d.mouseOwned:
    result.add "\x1b[?1003l"

proc resumeUnion*(d: TerminalDriver): string =
  ## The bytes that put this driver's own modes back when the process is
  ## continued after a stop (SIGTSTP, then SIGCONT): `nim-termctl` gives the
  ## terminal back before the stop and takes raw mode, the alternate screen,
  ## mouse capture, focus and extended keys again on the continue
  ## (`setExtraResume`); these follow — the hidden cursor, grapheme
  ## clustering, pixel and any-motion mouse. A whole frame is painted after
  ## them (`takeResumed`, in `nextEvent`).
  result = HideCursorBytes
  if d.graphemeOwned:
    result.add "\x1b[?2027h"
  if d.pixelMouseOwned:
    result.add "\x1b[?1016h"
  if d.mouseOwned:
    result.add MotionTrackingOnBytes
  result.add d.pointer.resumeBytes

proc registerRestore(d: TerminalDriver) =
  discard setExtraRestore(d.restoreUnion())
  discard setExtraResume(d.resumeUnion())

proc adoptCapabilities*(d: TerminalDriver; caps: TerminalCapabilities) =
  ## PLAT-46. Replace the negotiated capabilities after the start-up query
  ## round answered — a 24-bit terminal behind a conservative `TERM`, or a
  ## light background — and forget what the terminal is showing, so the next
  ## frame is a full one painted in the new colours rather than a diff against
  ## cells painted in the old. PLAT-68: and put the terminal's key reporting
  ## on the protocol the round decided.
  d.caps = caps
  if caps.pointer != d.pointer.caps:
    # Another dialect (or none): give back what the old one was told.
    if d.started:
      writeAll(d.outFd, d.pointer.restoreBytes)
    let wanted = d.pointer.wanted
    let hadWanted = d.pointer.hasWanted
    d.pointer = PointerEmitter(caps: caps.pointer, wanted: wanted,
                               hasWanted: hadWanted,
                               unfocused: d.pointer.unfocused)
    if d.started and hadWanted:
      writeAll(d.outFd, d.pointer.emit(wanted))
  d.emitter.caps = caps
  d.emitter.reset()
  d.applyKeyProtocol()
  # PLAT-71: grapheme clustering on, when the terminal recognised DEC 2027
  # and had it off — matching this front-end's own UAX #29 clustering — and
  # its reset registered before anything else is drawn.
  if d.started and caps.graphemeSet and not d.graphemeOwned:
    writeAll(d.outFd, "\x1b[?2027h")
    d.graphemeOwned = true
  if d.started:
    d.registerRestore()

proc setPointerShape*(d: TerminalDriver; shape: PointerShape) =
  ## The shape the shared function answered for the element under the pointer
  ## (Pointer-Affordances §5.3): written only when it differs from the last one
  ## written, and the restore re-registered with the shape it now owes.
  let bytes = d.pointer.emit(shape)
  if bytes.len > 0 and d.started:
    writeAll(d.outFd, bytes)
    d.registerRestore()

proc pointerFocusChanged*(d: TerminalDriver; focused: bool) =
  ## §5.3: focus-out gives the pointer back; focus-in applies the last shape.
  let bytes = d.pointer.focusChanged(focused)
  if bytes.len > 0 and d.started:
    writeAll(d.outFd, bytes)
    d.registerRestore()

proc takeExtra*(d: TerminalDriver) =
  ## Queue the second token a byte completed (`InputFramer.extra`) behind the
  ## one `feed` returned.
  if d.framer.extra.len > 0:
    d.buffered.add d.framer.extra
    d.framer.extra = ""

proc expectReplies*(d: TerminalDriver; on: bool) =
  ## Whether `ESC ]` / `ESC P` / `ESC _` begin a terminal's reply string. On
  ## from the moment the start-up queries are written until their DA1 fence
  ## comes back (or the reply window closes) — see `InputFramer`.
  d.framer.expectStrings = on

proc size*(d: TerminalDriver): TerminalSize =
  ## The terminal's current geometry, through the watcher when one exists so a
  ## reader and a subscriber cannot disagree.
  if d.watcher.isNil: terminalSizeOf(d.outFd) else: d.watcher.currentSize()

proc start*(d: TerminalDriver) =
  ## Claim the terminal: SIGWINCH, raw mode, the alternate screen, the cursor,
  ## mouse reporting if it was negotiated, and focus reporting.
  ##
  ## ORDER IS THE SAME AS `isonim_tui`'s own `PosixDriver.start`, and for its
  ## reasons: SIGWINCH first so a resize that arrives during startup is not
  ## lost; raw mode next, because it is what installs the signal-safe restore
  ## every step after it depends on; then the alternate screen, so the user's
  ## scrollback is already saved when anything is drawn.
  if d.started:
    return
  # THE EMITTER FORGETS WHAT THE TERMINAL IS SHOWING. It is about to be a
  # different screen — the alternate one — and diffing against a memory of the
  # screen this process is leaving would emit a delta onto a blank page.
  d.emitter.reset()
  d.watcher = newResizeWatcher(d.outFd)
  try:
    d.rawMode = enableRawMode(d.inFd)
    d.rawOwned = true
  except TermctlError:
    # NOT A TTY. Reported by leaving `rawOwned` false rather than by raising:
    # `main.nim` has already decided whether it has a screen (`stdoutIsTerminal`)
    # and a driver that raised here would turn redirected input into a
    # stack trace out of termios.
    discard
  d.altScreen = enterAltScreen(d.outFd)
  d.altOwned = true
  writeAll(d.outFd, HideCursorBytes)
  if d.caps.mouse:
    # SGR-1006 (`?1000h ?1006h`), which is what `app/input/mouse.decodeMouse`
    # decodes and what `TermAssert.sendMouseClick` writes. `mouseProtocol()`
    # reads `mpSgr` back off the terminal from this, and reads `mpNone` under
    # `--no-mouse` — the negotiation, observed from the terminal's side.
    d.mouseCapture = enableMouseCapture(d.outFd)
    d.mouseOwned = true
    # PLAT-47: MOTION TRACKING too, so a drag's drop indication and ghost
    # follow the pointer and a divider previews where it would land. Since
    # PLAT-48 ANY motion (`?1003`), so the pointer passing over the top bar's
    # controls shows each one's tooltip and key; a report over anything else
    # is dropped without a frame.
    writeAll(d.outFd, MotionTrackingOnBytes)
  # FOCUS REPORTING, UNCONDITIONALLY ONCE THE SCREEN IS OURS — outside the
  # mouse branch on purpose (see "Focus reporting" above): the VCS pane's
  # re-read on return (VCS-Panel.md's auto-refresh, the desktop's window
  # `focus` listener) does not depend on a pointer, and `--no-mouse` must
  # not switch it off.
  d.focusReporting = enableFocusReporting(d.outFd)
  d.started = true
  d.registerRestore()
  # PLAT-68: EXTENDED KEY REPORTING IS NOT ASKED FOR HERE. Until the start-up
  # round has run, `caps.keyProtocol` is the environment's guess; the round
  # (`terminal_probe.negotiateOnTerminal`) asks the terminal, and its
  # `adoptCapabilities` turns on what the terminal answered — on the
  # alternate screen this has just entered, which the Kitty flag stack needs.

const
  PixelMouseOnBytes* = "\x1b[?1016h"
  PixelMouseOffBytes = "\x1b[?1016l"
    ## PLAT-51: SGR-pixel mouse reporting (DECSET 1016) — the same reports as
    ## SGR-1006, in pixels.

proc enablePixelMouse*(d: TerminalDriver) =
  ## PLAT-51 (Layout-ViewModel §4.2.2): switch the mouse's reports to PIXELS,
  ## on a terminal the start-up round found recognising 1016 and saying its
  ## cell size (`terminal_probe.mouseMetricsOf`). Only while the mouse is
  ## ours; undone by `stop`.
  if d.mouseOwned and not d.pixelMouseOwned:
    writeAll(d.outFd, PixelMouseOnBytes)
    d.pixelMouseOwned = true
    d.registerRestore()

proc stop*(d: TerminalDriver) =
  # The input reader first (`inputReaderLoop`): once the terminal is given
  # back, a byte typed for the shell is the shell's.
  if d.readerCtl >= 0:
    discard posix.close(d.readerCtl)
    d.readerCtl = -1
  ## Give the terminal back. Idempotent, and safe to call after a failed
  ## `start`.
  ##
  ## The same order `nim-termctl`'s signal handler uses, so a clean exit and a
  ## SIGTERM leave the terminal in the same state: key reporting undone, mouse
  ## off, focus reporting off, alternate screen left, cursor shown, termios
  ## restored last.
  if d.keyReporting.active:
    # Before the alternate screen is left: the Kitty pop must reach the
    # screen its push was made on.
    disableKeyReporting(d.keyReporting)
  d.framer.altChordsAsCsiU = false
  # PLAT-71: THE ONE RESTORE BUFFER (`restoreUnion`) — 2027, 2026, 1016,
  # 1003 — the same bytes a SIGTERM or a crash writes, then forgotten.
  if d.started:
    writeAll(d.outFd, d.restoreUnion())
    d.pointer.pushed = false
    d.pointer.dirty = false
    discard setExtraRestore("")
    discard setExtraResume("")
  d.graphemeOwned = false
  d.pixelMouseOwned = false
  if d.mouseOwned:
    disableMouseCapture(d.mouseCapture)
    d.mouseOwned = false
  # DECSET 1004 is not per-screen, so its place relative to leaving the
  # alternate screen is not load-bearing; it sits with the other input
  # modes, before the screen is given back, so every mode this driver asked
  # for is undone before the user's shell can see a byte.
  disableFocusReporting(d.focusReporting)
  if d.altOwned:
    leaveAltScreen(d.altScreen)
    d.altOwned = false
  writeAll(d.outFd, ShowCursorBytes)
  if d.rawOwned:
    disableRawMode(d.rawMode)
    d.rawOwned = false
  d.started = false

proc paint*(d: TerminalDriver; rows: seq[StyledRow];
            prologue = ""; epilogue = "";
            overlays: seq[FrameOverlay] = @[]) =
  ## One frame, degraded to the negotiated tier and written in ONE `write(2)`
  ## loop.
  ##
  ## `degradeRows` is the choke point CTUI-11's gate rests on: every span's
  ## style goes through `app/theme/degradation`, so "the monochrome screen
  ## carries no colour attributes" is a property of this call rather than a
  ## claim about the eighteen view modules that painted the spans.
  ##
  ## ONE WRITE, and that is what makes the DEC 2026 bracket worth emitting: a
  ## frame split across several `write(2)` calls gives the terminal a chance to
  ## render between them, which is the tear the bracket exists to prevent.
  ##
  ## CTUI-14 put `host/ssh_tuning.FrameEmitter` between the buffer and the
  ## write. What reaches the terminal is now usually the RUNS that changed
  ## rather than the whole screen — §8's 250-byte budget for a single line step
  ## is not reachable any other way — and the emitter's own contract is that a
  ## diffed frame and a full frame leave a terminal in the same state.
  let sz = d.size()
  let degraded = degradeRows(rows, d.caps)
  let buf = composite(degraded, sz.cols, sz.rows, overlays, d.caps)
  let stream = d.emitter.emit(buf, prologue, epilogue)
  writeAll(d.outFd, stream)
  d.coalescer.noteFlush()
  inc d.framesPainted
  d.bytesEmitted += stream.len

proc monoNowMs(): int64 = (getMonoTime() - MonoTime()).inMilliseconds

const ReaderChunk = 4000
  ## One read's payload at most, so a record (an 8-byte stamp, a 4-byte
  ## length, the bytes) is under `PIPE_BUF` and reaches the pipe whole.

proc inputReaderLoop(a: InputReaderArgs) {.thread.} =
  ## Block on the terminal; stamp each read when it returns; write it to the
  ## loop's pipe as one record. A zero-length record is end-of-file. Ends
  ## when the control pipe is closed (`stopReader`).
  var rec: array[12 + ReaderChunk, char]
  while true:
    var fds = [TPollfd(fd: a.src, events: POLLIN),
               TPollfd(fd: a.ctl, events: POLLIN)]
    if posix.poll(addr fds[0], 2, -1) < 0:
      if errno == EINTR: continue
      break
    if fds[1].revents != 0:
      break
    if fds[0].revents == 0:
      continue
    var n = posix.read(a.src, addr rec[12], ReaderChunk)
    if n < 0:
      if errno == EINTR or errno == EAGAIN: continue
      n = 0
    var stamp = monoNowMs()
    var len32 = int32(n)
    copyMem(addr rec[0], addr stamp, 8)
    copyMem(addr rec[8], addr len32, 4)
    var off = 0
    let total = 12 + n
    while off < total:
      let w = posix.write(a.dst, addr rec[off], total - off)
      if w < 0:
        if errno == EINTR: continue
        return
      off += w
    if n == 0:
      return

proc ensureReader(d: TerminalDriver) =
  if d.readerStarted: return
  d.readerStarted = true
  var data, ctl: array[2, cint]
  if pipe(data) != 0 or pipe(ctl) != 0:
    return
  d.readerOut = data[0]
  d.readerCtl = ctl[1]
  createThread(d.reader, inputReaderLoop, (d.inFd, data[1], ctl[0]))

proc stopReader*(d: TerminalDriver) =
  ## End the input reader (it wakes on the control pipe closing): the
  ## terminal is being given back, and a byte typed for the shell must not
  ## be taken.
  if d.readerCtl >= 0:
    discard posix.close(d.readerCtl)
    d.readerCtl = -1

proc inputFd*(d: TerminalDriver): cint =
  ## The descriptor that is readable when input is waiting: the reader's
  ## pipe once it runs, else `inFd`. A caller that waits for a key outside
  ## `nextEvent` (`stdio_backend.DapReadBound.interruptFd`) waits on this.
  d.ensureReader()
  if d.readerOut >= 0: d.readerOut else: d.inFd

proc fillInput*(d: TerminalDriver) =
  ## Take EVERYTHING the input reader has handed over, without waiting, onto
  ## the driver's own buffer, each byte with the stamp the reader gave it
  ## when it arrived (`lastByteMs`). Called on every turn of the loop.
  d.ensureReader()
  if d.inEof or d.readerOut < 0: return
  var buf: array[16384, char]
  while true:
    var rs: TFdSet
    FD_ZERO(rs)
    FD_SET(d.readerOut, rs)
    var tv: Timeval
    if posix.select(d.readerOut + 1, addr rs, nil, nil, addr tv) <= 0:
      break
    let n = posix.read(d.readerOut, addr buf[0], buf.len)
    if n <= 0:
      if n < 0 and errno == EINTR: continue
      if n == 0: d.inEof = true
      break
    let start = d.readerRaw.len
    d.readerRaw.setLen(start + n)
    copyMem(addr d.readerRaw[start], addr buf[0], n)
    if n < buf.len: break
  var at = 0
  while d.readerRaw.len - at >= 12:
    var stamp: int64
    var len32: int32
    copyMem(addr stamp, addr d.readerRaw[at], 8)
    copyMem(addr len32, addr d.readerRaw[at + 8], 4)
    let n = int(len32)
    if d.readerRaw.len - at - 12 < n: break
    if n == 0:
      d.inEof = true
    for i in 0 ..< n:
      d.inBytes.add d.readerRaw[at + 12 + i]
      d.inStamps.add stamp
    at += 12 + n
  if at > 0:
    d.readerRaw = d.readerRaw[at .. ^1]

proc takeByte*(d: TerminalDriver; timeoutMs: int; wakeFd: cint = -1;
               auxWakeFd: cint = -1; extraWakeFds: openArray[cint] = []): int =
  ## `readByteWithTimeout` on the terminal, through the driver's buffer: a
  ## byte already handed over first, with its arrival stamp; otherwise wait
  ## (on the reader's pipe and the wake descriptors) for one.
  if d.inHead >= d.inBytes.len:
    d.fillInput()
  if d.inHead < d.inBytes.len:
    result = ord(d.inBytes[d.inHead])
    d.lastByteMs = d.inStamps[d.inHead]
    inc d.inHead
    if d.inHead == d.inBytes.len:
      d.inBytes.setLen(0)
      d.inStamps.setLen(0)
      d.inHead = 0
    return
  if d.inEof:
    return ReadEof
  if d.readerOut < 0:
    # No reader (the pipes could not be made): the terminal, read directly.
    result = readByteWithTimeout(timeoutMs, d.inFd, wakeFd, auxWakeFd,
                                 extraWakeFds)
    if result >= 0: d.lastByteMs = monoNowMs()
    return
  # Wait for the reader's pipe or a wake. `readByteWithTimeout` would read a
  # byte of the pipe's framing, so it is asked with a descriptor that is
  # never readable and the reader's pipe among the wakes: readable input
  # answers `ReadWoke`, and is then taken.
  var wakes = @extraWakeFds
  wakes.add d.readerOut
  let r = readByteWithTimeout(timeoutMs, cint(-1), wakeFd, auxWakeFd, wakes)
  if r == ReadEof: return ReadEof
  d.fillInput()
  if d.inHead < d.inBytes.len:
    return d.takeByte(0)
  if d.inEof: return ReadEof
  r

proc inputPending*(d: TerminalDriver): bool =
  ## Whether there is input this process has already been given and has not
  ## handled — either framed onto `buffered`, or sitting on the input fd.
  ##
  ## THE WHOLE OF THE COALESCING CONTRACT RESTS ON THIS ANSWER, and it is a
  ## zero-timeout `select` rather than a guess: `ssh_tuning.hold` defers a frame
  ## only when this is true, so a keystroke that arrives with nothing behind it
  ## is answered by a paint on the same turn of the loop. A conservative
  ## implementation that ever said `true` when the user was idle would trade
  ## exactly the latency §8's p50 budget is about.
  if d.buffered.len > 0 or d.inHead < d.inBytes.len:
    return true
  d.fillInput()
  if d.inHead < d.inBytes.len:
    return true
  if d.readerOut >= 0:
    return false
  var rs: TFdSet
  FD_ZERO(rs)
  FD_SET(d.inFd, rs)
  var tv: Timeval
  tv.tv_sec = posix.Time(0)
  tv.tv_usec = 0
  posix.select(d.inFd + 1, addr rs, nil, nil, addr tv) > 0

proc holdFrame*(d: TerminalDriver; alsoPending = false): bool =
  ## Whether to skip the repaint for the input just handled because more input
  ## is already waiting. See `ssh_tuning.WriteCoalescer`.
  ##
  ## `alsoPending` is for input that never touched this driver's fd:
  ## `host/key_journal.nim`'s replay feeds the runtime from a file, and a
  ## replayed burst has to coalesce exactly as a typed one does or the
  ## benchmark that drives it would be measuring a path the user never takes.
  d.coalescer.hold(alsoPending or d.inputPending())

const
  InterruptKeys*: array[2, string] = ["Ctrl+c", "q"]
    ## The KEYS that END A WAIT the user did not ask to be in — compared as
    ## key names, not bytes (PLAT-68): with the Kitty protocol on, `Ctrl+c`
    ## arrives as `CSI 99 ; 5 u` and a byte comparison against `0x03` would
    ## leave the user no way out of a stalled open.
    ##
    ## §4.2's two quit bindings and nothing else. `Ctrl+d` is deliberately
    ## absent: §4.2 binds it to "Half Page Down", and a user who reached for a
    ## scroll while a trace was opening must not have the trace closed under
    ## them. `Esc` is absent for the framing reason `docs/tui-testing.md`
    ## records — a lone `\x1b` is held as the prefix of every escape sequence,
    ## so it is not a token a single keystroke can produce.

proc absorbInterruptByte*(d: TerminalDriver): bool =
  ## Read ONE byte from the input fd, frame it, queue it, and say whether it
  ## asks the current wait to end.
  ##
  ## CTUI-14's escape hatch, and the callback behind
  ## `stdio_backend.DapReadBound.onInterrupt`. It exists because the terminal
  ## is already in raw mode when the DAP handshake runs: `cfmakeraw` has
  ## cleared `ISIG`, so `Ctrl+c` is a byte on this fd and NOT a signal, and
  ## with no input loop yet running there was nothing on the other side of it.
  ##
  ## THE BYTE IS NEVER DROPPED. It goes through the same `InputFramer` the
  ## loop uses and any complete token lands on `d.buffered`, which `nextEvent`
  ## drains first — so a user who typed ahead while the trace was opening finds
  ## their keys waiting for them rather than eaten by the adapter.
  #
  # EVERY BYTE THAT CAME WITH IT TOO. Reading one byte reads what arrived with
  # it onto the driver's buffer (`takeByte`), where the caller's `select` on
  # the fd can no longer see it: a `q` typed in the same burst as other keys
  # would never end the wait. So the whole burst is framed here.
  var got = d.takeByte(0)
  if got < 0:
    # EOF on the terminal is itself a reason to stop waiting: there is nobody
    # left to show the trace to.
    return got == ReadEof
  while got >= 0:
    let (complete, token) = d.framer.feed(char(got))
    if complete:
      d.buffered.add token
      d.takeExtra()
      if keyName(token, d.eraseByte) in InterruptKeys:
        result = true
    if d.inHead >= d.inBytes.len:
      break
    got = d.takeByte(0)

func tokenEvent*(token: string): DriverEvent =
  ## One complete framed token as the event the loop receives: `dekFocus` for
  ## a focus report (`focusReportOf`), `dekToken` for everything else.
  ##
  ## THE ONE PLACE A REPORT IS TOLD FROM A KEY, and every token `nextEvent`
  ## delivers goes through it — the ones read now and the ones
  ## `absorbInterruptByte` queued while the trace was opening, so a window
  ## switch made during a slow open is still a focus event and not a stray
  ## key handed to the keymap afterwards.
  case focusReportOf(token)
  of frGained: DriverEvent(kind: dekFocus, token: token, focused: true)
  of frLost: DriverEvent(kind: dekFocus, token: token, focused: false)
  of frNone: DriverEvent(kind: dekToken, token: token)

proc nextEvent*(d: TerminalDriver; timeoutMs: int = 100): DriverEvent =
  ## Block until a token, a focus report, a resize, a timeout or end-of-input.
  ##
  ## ONE BYTE PER CALL through the framer, which is what keeps a multi-byte
  ## escape sequence from being split across two of the caller's iterations: a
  ## partial sequence leaves `dekIdle` and the framer holding it, so the caller
  ## repaints nothing and comes straight back.
  ##
  ## TOKENS TAKEN BY `absorbInterruptByte` COME OUT HERE FIRST, in the order
  ## they were typed. Reaching for the kernel while `d.buffered` still held a
  ## key would deliver the user's input out of order — and, for the `Ctrl+c`
  ## that ended a stalled open, would deliver it never.
  if d.buffered.len > 0:
    let token = d.buffered[0]
    d.buffered.delete(0)
    return tokenEvent(token)
  # AN ESCAPE PRESS THE FRAMING DROPPED as a key (`InputFramer.droppedPresses`),
  # after the tokens typed with it.
  if d.framer.droppedPresses > 0:
    dec d.framer.droppedPresses
    return DriverEvent(kind: dekEscapePress)
  # Everything the input reader has handed over, with its arrival stamps
  # (`fillInput`).
  d.fillInput()
  # A LONE `ESC` IS THE KEY ONCE `EscDelayMs` PASSES WITH NOTHING AFTER IT.
  # The read below waits no longer than the time left, so the key arrives
  # `EscDelayMs` after it was pressed rather than on the next keystroke.
  let clock = (getMonoTime() - MonoTime()).inMilliseconds
  #
  # …UNLESS THE REST OF A SEQUENCE IS ALREADY WAITING. A loop that was busy
  # (a repaint, a step's round trip) can come back after the delay with the
  # tail of a sequence sitting unread: `ESC`, then `O P` written a few
  # milliseconds later by a terminal or a pty that split `F1`. Declaring the
  # `Esc` then typed `O` and `P` into the document. So a waiting `[` or `O`
  # (a CSI's or an SS3's introducer) continues the sequence; any other
  # waiting byte is a key of its own, after the `Esc`.
  if d.framer.escDue(clock) and d.framer.holdsStringIntro:
    # §4.3: an `ESC ]` / `ESC P` / `ESC _` held outside the reply window. A
    # byte already waiting decides it (a late answer's next byte, or a key
    # typed ahead); with none it is the old key, the byte alone.
    if d.inputPending():
      let nb = d.takeByte(0)
      if nb >= 0:
        var (complete, token) = d.framer.feed(char(nb))
        while not complete and d.framer.pending.len > 0:
          let more = d.takeByte(0)
          if more < 0:
            break
          (complete, token) = d.framer.feed(char(more))
        d.takeExtra()
        if complete:
          return tokenEvent(token)
        return DriverEvent(kind: dekIdle)
    let key = d.framer.introKey
    d.framer.reset()
    return tokenEvent(key)
  if d.framer.escDue(clock):
    var next = -1
    if d.inputPending():
      next = d.takeByte(0)
    # …AND SO DOES A TERMINAL'S ANSWER WAITING BEHIND IT. `ESC P 1 $ r …` (a
    # DECRQSS answer), `ESC ] 1 1 ;` (OSC 11) and `ESC _ G` (a graphics
    # answer) arrive in one write like any sequence, and the `ESC` can be held
    # alone with the rest unread: the start-up round's bound ran out right
    # after reading it, or the loop was busy. Declared the `Esc` key, the
    # answer's text went into the document (`P1$r48:2:1:2:3m` at the start of
    # an Edit-mode file, measured under load). Only when the byte after the
    # introducer is waiting too AND begins an answer's shape (`replyStart`):
    # an `Esc` then `P` typed into a busy loop is still the `Esc` key and `P`.
    var after = -1
    if next >= 0 and char(next) in {']', 'P', '_'} and d.inputPending():
      after = d.takeByte(0)
    let answer = after >= 0 and replyStart(char(next), char(after))
    if next >= 0 and (char(next) in {'[', 'O'} or answer):
      var (complete, token) = d.framer.feed(char(next))
      if answer and not complete:
        (complete, token) = d.framer.feed(char(after))
      while not complete and d.framer.pending.len > 0:
        let more = d.takeByte(0)
        if more < 0:
          break
        (complete, token) = d.framer.feed(char(more))
      d.takeExtra()
      if complete:
        return tokenEvent(token)
      return DriverEvent(kind: dekIdle)
    # The second `ESC` of a pair, continued by nothing, is dropped: the pair
    # was one `Esc`, already delivered.
    let paired = d.framer.paired
    d.framer.reset()
    if paired and next >= 0 and next != ord(Esc) and
       (next < ord(' ') or next == 0x7f) and after < 0:
      # The pair's second `ESC` and a control byte waiting behind it: the Alt
      # chord, as the framer reads it when the two arrive while it is
      # reading (`InputFramer.feed`).
      d.takeExtra()
      return tokenEvent(Esc & $char(next))
    if paired and next >= 0:
      # The pair's second `ESC`, dropped for the byte waiting behind it (a
      # key, or another `ESC` that begins what follows): not a key, still a
      # press.
      inc d.framer.droppedPresses
    if next >= 0:
      # The waiting byte, framed after the `Esc` (an `ESC` begins a new
      # sequence, held from now).
      let (complete, token) = d.framer.feed(char(next))
      if complete:
        d.buffered.add token
      d.takeExtra()
      if after >= 0:
        # The byte read to see whether an answer followed, and none did: a
        # key of its own, after the introducer's.
        let (afterDone, afterToken) = d.framer.feed(char(after))
        if afterDone:
          d.buffered.add afterToken
        d.takeExtra()
      if d.framer.holdsEscPrefix:
        d.framer.escSinceMs = (getMonoTime() - MonoTime()).inMilliseconds
      if paired and d.buffered.len > 0:
        let first = d.buffered[0]
        d.buffered.delete(0)
        return tokenEvent(first)
    if not paired:
      return DriverEvent(kind: dekToken, token: $Esc)
    if next >= 0:
      return DriverEvent(kind: dekIdle)
    # The pair's second `ESC`, continued by nothing: dropped as a key, still
    # a press for the recovery chord.
    return DriverEvent(kind: dekEscapePress)
  var wait = timeoutMs
  if d.framer.holdsEscPrefix:
    let left = int(EscDelayMs - (clock - d.framer.escSinceMs))
    if wait < 0 or left < wait: wait = max(0, left)
  let wake = if d.watcher.isNil: cint(-1) else: resizeWakeFd()
  let extra = if d.extraWakeFds.isNil: @[] else: d.extraWakeFds()
  let b = d.takeByte(wait, wake, d.auxWakeFd, extra)
  if b == ReadEof:
    return DriverEvent(kind: dekEof)
  if b < 0:
    # A STOP WAS CONTINUED (SIGTSTP, then SIGCONT): the terminal was given
    # back and taken again, so it no longer shows the last frame — the
    # emitter forgets it and the loop paints a whole one, at whatever size
    # the terminal has now.
    if takeResumed():
      d.emitter.reset()
      if not d.watcher.isNil:
        discard d.watcher.pump()
      return DriverEvent(kind: dekResize, size: d.size())
    if not d.watcher.isNil and d.watcher.pump():
      return DriverEvent(kind: dekResize, size: d.watcher.currentSize())
    if d.framer.escDue((getMonoTime() - MonoTime()).inMilliseconds):
      if d.framer.holdsStringIntro:
        let key = d.framer.introKey
        d.framer.reset()
        return tokenEvent(key)
      let paired = d.framer.paired
      d.framer.reset()
      if not paired:
        return DriverEvent(kind: dekToken, token: $Esc)
      return DriverEvent(kind: dekEscapePress)
    return DriverEvent(kind: dekIdle)
  var (complete, token) = d.framer.feed(char(b))
  # PLAT-48: THE REST OF A SEQUENCE THAT IS ALREADY WAITING IS TAKEN NOW.
  # A terminal writes an escape sequence in one write, so when its `ESC` is
  # read the remaining bytes are already in the kernel's buffer. Reading them
  # one per call let the caller's work between two calls — a repaint, an idle
  # tick — run past `EscDelayMs` with `ESC` held, and `escDue` then split a
  # mouse report queued behind a debugger step into a lone `Esc` and the keys
  # `[ < 0 ; 5 1 ; 1 m` (a pointer release became `[` = "previous call",
  # `1` = focus the call stack, `m` = memory dump). The delay now only ever
  # measures bytes that had NOT arrived.
  while not complete and d.framer.pending.len > 0:
    let more = d.takeByte(0)
    if more < 0:
      break
    (complete, token) = d.framer.feed(char(more))
  # A lone `ESC` held from now — a pair's second, delivered with the pair's
  # `Esc` token, included — waits `EscDelayMs` from this moment.
  if d.framer.holdsEscPrefix and d.framer.escSinceMs == 0:
    d.framer.escSinceMs = (getMonoTime() - MonoTime()).inMilliseconds
  d.takeExtra()
  if complete:
    return tokenEvent(token)
  DriverEvent(kind: dekIdle)

proc nowMs*(): int64 =
  ## A monotonic millisecond clock, for `keymap.resolve`'s bounded pending
  ## timeout.
  ##
  ## MONOTONIC AND NOT WALL-CLOCK: `PendingTimeoutMs` is a duration, and a
  ## `Ctrl+w` prefix must not expire because NTP stepped the clock backwards
  ## while the user was deciding which pane to focus.
  (getMonoTime() - MonoTime()).inMilliseconds

proc describe*(d: TerminalDriver): string =
  ## For a status line or a failure message: what was negotiated and what has
  ## been drawn.
  let sz = d.size()
  $sz.cols & "x" & $sz.rows & "  " & describe(d.caps) &
    "  frames=" & $d.framesPainted & " bytes=" & $d.bytesEmitted
