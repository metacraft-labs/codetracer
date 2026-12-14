## The lone-`ESC` delay — the terminal driver delivers the Esc KEY.
##
## Run:
##   nim c -r <tui lane flags> src/frontend/tui/tests/test_esc_delay.nim
##
## A terminal sends the Esc key as the single byte that also begins every
## escape sequence, so only time tells them apart. Until 2026-09-23 the driver
## held a lone `ESC` until the NEXT byte and then dropped it, so under the Vim
## and Kakoune keymaps one press of `Esc` never left insert mode in a real
## terminal. `host/terminal_driver.EscDelayMs` is the repair; this suite drives
## `nextEvent` over a REAL pipe with real waits:
##
##   * a lone `ESC` becomes the `Esc` token after `EscDelayMs`, not before;
##   * an escape sequence written in one burst is still ONE token, not an Esc
##     followed by its tail;
##   * `ESC ESC` still yields exactly one `Esc` immediately — the framing every
##     earlier pty suite relies on is unchanged;
##   * an `ESC` followed by an ordinary key AFTER the delay is two tokens —
##     the key-press sequence of a Vim user leaving insert mode;
##   * a sequence already waiting behind its `ESC` is one token even when the
##     reader comes back after the delay (PLAT-48);
##   * an `Esc` the reader had not finished with when the next key's escape
##     sequence arrived — `ESC` and then, within the delay, `ESC O P` — is
##     `Esc` and then `F1`, never `Esc`, `O`, `P` (the keymap selector's
##     DIFF-12 pty case typed that `P` into its document on a loaded machine,
##     codetracer-pm issue 2026-10-26);
##   * a held `ESC` whose sequence's tail arrived within the delay but was
##     read late is that sequence, not `Esc` and its tail as keys (the same
##     case's second cause, issue 2026-10-29).
##
## NO MOCKS: a real pipe, the shipped driver, the shipped framer.

import std/[monotimes, os, posix, strutils, times, unittest]
import ../../../common/assertion_tally

import ../host/terminal_driver
import ../host/terminal_probe
import ../../../common/key_names
import ../app/theme/capabilities

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc pipeDriver(): (TerminalDriver, cint) =
  var fds: array[2, cint]
  doAssert pipe(fds) == 0
  (newTerminalDriver(caps(), inFd = fds[0], outFd = fds[1]), fds[1])

proc put(fd: cint; bytes: string) =
  doAssert write(fd, unsafeAddr bytes[0], bytes.len) == bytes.len

proc nextToken(d: TerminalDriver; budgetMs: int): (string, int64) =
  ## The next token and how long it took, or "" if none came in `budgetMs`.
  let t0 = getMonoTime()
  while (getMonoTime() - t0).inMilliseconds < budgetMs:
    let ev = d.nextEvent(20)
    if ev.kind == dekToken:
      return (ev.token, (getMonoTime() - t0).inMilliseconds)
  ("", (getMonoTime() - t0).inMilliseconds)

proc events(d: TerminalDriver; budgetMs: int): seq[string] =
  ## Every token and Escape press in `budgetMs`, in order: a token as its
  ## bytes, a press (`dekEscapePress`) as "press".
  let t0 = getMonoTime()
  while (getMonoTime() - t0).inMilliseconds < budgetMs:
    let ev = d.nextEvent(20)
    case ev.kind
    of dekToken: result.add ev.token
    of dekEscapePress: result.add "press"
    else: discard

suite "the lone ESC delay, over a real pipe":

  test "a lone ESC is the Esc key after EscDelayMs, and not before":
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let (tok, took) = d.nextToken(1000)
    checkpoint("took " & $took & " ms")
    ck tok == "\x1b"
    # One millisecond of slack: both clocks are truncated to whole ms.
    ck took >= EscDelayMs - 1
    ck took < 500

  test "a sequence written in one burst is one token":
    let (d, w) = pipeDriver()
    w.put("\x1b[A")
    let (tok, _) = d.nextToken(1000)
    ck tok == "\x1b[A"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "ESC ESC still yields exactly one Esc, at once":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b")
    let (tok, took) = d.nextToken(1000)
    ck tok == "\x1b"
    ck took < EscDelayMs
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "Esc, a pause, then `j` is two tokens — leaving insert mode, then a motion":
    # THE LOOP IS READING while the user pauses, as the shipped input loop is:
    # the Esc is delivered by the delay, and `j` is its own key after it.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let (first, _) = d.nextToken(1000)
    os.sleep(30)
    w.put("j")
    let (second, _) = d.nextToken(1000)
    ck first == "\x1b"
    ck second == "j"

  test "ESC and a letter in ONE burst are one token — Alt+<letter>":
    # What a terminal sends for Alt+<letter>, and indistinguishable from an Esc
    # and a key typed faster than one read. Until PLAT-51 the ESC was dropped
    # and the letter honoured, which made the desktop's Alt+T ("Add
    # tracepoint" on the read-only editor's caret) unreachable from a real
    # terminal. A DECISION, as this case said a change here would be: the
    # burst is framed as ONE token that `keyName` names `Alt+j`, and the
    # runtime treats an Alt chord it does not bind as the letter alone
    # (`runtime.handleToken`, pinned by `test_plat51_parity`), so what a user
    # typing Esc-then-a-key fast gets is unchanged.
    let (d, w) = pipeDriver()
    w.put("\x1bj")
    let (tok, _) = d.nextToken(1000)
    ck tok == "\x1bj"
    ck keyName(tok) == "Alt+j"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "a fully queued mouse report is delivered by one nextEvent call":
    # PLAT-48 consumes bytes that are already waiting before returning to the
    # caller's work. nextToken would hide an intermediate idle event: the
    # late-ESC continuation path can rescue the same report on a later call.
    # This real-pipe case therefore observes the public event boundary itself.
    let (d, w) = pipeDriver()
    const report = "\x1b[<0;51;1m"
    w.put(report)
    let first = d.nextEvent(20)
    checkpoint("first event " & $first.kind & " " & first.token.escape)
    ck first.kind == dekToken
    ck first.token == report
    os.sleep(int(EscDelayMs) * 3)
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "a sequence already waiting behind its ESC is one token, however late the reader":
    # Exercise the OTHER path independently: ESC really was read alone, then
    # the mouse report's tail arrived while the caller was busy. The first
    # event after returning late must still be the complete report, without
    # leaking ESC or requiring another caller turn to assemble its tail.
    let (d, w) = pipeDriver()
    const report = "\x1b[<0;51;1m"
    w.put("\x1b")
    let held = d.nextEvent(20)
    ck held.kind == dekIdle
    w.put("[<0;51;1m")
    os.sleep(int(EscDelayMs) * 3)
    let first = d.nextEvent(20)
    checkpoint("late event " & $first.kind & " " & first.token.escape)
    ck first.kind == dekToken
    ck first.token == report
    let (none, _) = d.nextToken(150)
    ck none == ""

suite "an Esc, then another key's escape sequence":

  test "ESC ESC O P in one burst is Esc, then F1":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1bOP")
    let (first, _) = d.nextToken(1000)
    let (second, _) = d.nextToken(1000)
    checkpoint("got " & first.escape & " " & second.escape)
    ck first == "\x1b"
    ck second == "\x1bOP"
    ck keyName(second) == "F1"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "an ESC held, then F1 within the delay: Esc, then F1":
    # The race itself: the reader holds the `Esc` (the delay has not run
    # out) when `F1`'s three bytes arrive. Before 2026-10-27 the second
    # `ESC` was consumed as the pair's `Esc` and `O`, `P` were typed.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let held = d.nextEvent(5)
    ck held.kind == dekIdle
    os.sleep(5)
    w.put("\x1bOP")
    let (first, _) = d.nextToken(1000)
    let (second, _) = d.nextToken(1000)
    checkpoint("got " & first.escape & " " & second.escape)
    ck first == "\x1b"
    ck second == "\x1bOP"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "an ESC held, F1's tail arriving within the delay, the reader back late: F1":
    # The reader holds the `ESC`; `O P` arrive 5 ms later (a split write);
    # the reader is busy past the delay before it asks again. The tail is
    # waiting, so it is read: `F1`, not `Esc`, `O`, `P`.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let held = d.nextEvent(5)
    ck held.kind == dekIdle
    os.sleep(5)
    w.put("OP")
    os.sleep(int(EscDelayMs) * 3)
    let (first, _) = d.nextToken(1000)
    checkpoint("got " & first.escape)
    ck first == "\x1bOP"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "an ESC held, a key arriving within the delay, the reader back late: Esc, then the key":
    # The same late reader, but the waiting byte begins no sequence: it is a
    # key of its own after the `Esc` (Vim's `Esc` `j`), not `Alt+j`.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    discard d.nextEvent(5)
    os.sleep(5)
    w.put("j")
    os.sleep(int(EscDelayMs) * 3)
    ck d.nextToken(1000)[0] == "\x1b"
    ck d.nextToken(1000)[0] == "j"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "ESC ESC [ A is Esc, then Up; ESC ESC j is Esc, then j":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b[A")
    ck d.nextToken(1000)[0] == "\x1b"
    ck d.nextToken(1000)[0] == "\x1b[A"
    w.put("\x1b\x1bj")
    ck d.nextToken(1000)[0] == "\x1b"
    ck d.nextToken(1000)[0] == "j"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "Esc, then Ctrl+Alt+K, in one burst: Esc, then the chord":
    # A user's Esc and then Ctrl+Alt+K (`ESC 0x0b`), typed while the loop is
    # busy, reach the kernel together. The pair's second `ESC` is the
    # chord's Alt, as a lone `ESC` and a control byte frame as Alt.
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b\x0b")
    ck d.nextToken(1000)[0] == "\x1b"
    ck d.nextToken(1000)[0] == "\x1b\x0b"
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "Esc held alone, then Ctrl+Alt+K waiting behind it for a late reader: Esc, then the chord":
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let held = d.nextEvent(20)
    ck held.kind == dekIdle
    w.put("\x1b\x0b")
    os.sleep(int(EscDelayMs) * 3)
    var got: seq[string]
    let t0 = getMonoTime()
    while got.len < 2 and (getMonoTime() - t0).inMilliseconds < 1000:
      let ev = d.nextEvent(20)
      if ev.kind == dekToken: got.add ev.token
    checkpoint("tokens " & $got)
    ck got == @["\x1b", "\x1b\x0b"]

  test "ESC ESC ESC is two Escs, as it always was":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b\x1b")
    ck d.nextToken(1000)[0] == "\x1b"
    ck d.nextToken(1000)[0] == "\x1b"
    let (none, _) = d.nextToken(200)
    ck none == ""

suite "Escape presses the keymap reads as one Esc, for the recovery chord":
  # The plugins' recovery chord (Extensibility-Model §11.7.6) is three Escape
  # PRESSES within a second. A pair read in one burst is one `Esc` key; its
  # second `ESC`, continued by nothing, is still a press.

  test "ESC ESC ESC in one burst: two Escs and one press, three in all":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b\x1b")
    ck d.events(400) == @["\x1b", "\x1b", "press"]

  test "ESC ESC: one Esc, then one press":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b")
    ck d.events(400) == @["\x1b", "press"]

  test "a lone ESC is a key and no extra press":
    let (d, w) = pipeDriver()
    w.put("\x1b")
    ck d.events(400) == @["\x1b"]

  test "a pair continued by a key: Esc, the key, and the dropped ESC's press":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1bj")
    ck d.events(400) == @["\x1b", "j", "press"]

  test "ESC ESC ESC then a key in one burst: three presses in all":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b\x1bj")
    ck d.events(400) == @["\x1b", "\x1b", "j", "press"]

  test "a pair held for a late reader, another ESC waiting behind it: Esc, press, Esc":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b")
    ck d.nextToken(1000)[0] == "\x1b"
    w.put("\x1b")
    os.sleep(int(EscDelayMs) * 3)
    ck d.events(400) == @["press", "\x1b"]

  test "a pair continued by an escape sequence is no press: the ESC begins it":
    let (d, w) = pipeDriver()
    w.put("\x1b\x1b[A")
    ck d.events(400) == @["\x1b", "\x1b[A"]

suite "every key carries when it was read, for the recovery chord":
  # The chord is timed on when each `Escape` was READ (`lastByteMs`), not on
  # when the loop handled it (Extensibility-Model §11.7.6). The driver reads
  # everything pending on each turn (`fillInput`), so keys that reached the
  # terminal together carry one stamp, however slowly the loop then takes
  # them one by one.

  proc stamped(d: TerminalDriver; budgetMs, stallMs: int): seq[(string, int64)] =
    ## Every token and press in `budgetMs`, with `lastByteMs`, the loop
    ## stalling `stallMs` after each (a repaint, a step's round trip).
    let t0 = getMonoTime()
    while (getMonoTime() - t0).inMilliseconds < budgetMs:
      let ev = d.nextEvent(20)
      case ev.kind
      of dekToken: result.add (ev.token, d.lastByteMs)
      of dekEscapePress: result.add ("press", d.lastByteMs)
      else: continue
      os.sleep(stallMs)

  test "keys written together carry one stamp, though the loop takes 600 ms over each":
    # Plain keys, so the stamps are the subject and not how a held `ESC` is
    # framed when it falls due (`ESC` pairs have suites of their own above).
    let (d, w) = pipeDriver()
    w.put("jkl")
    let got = d.stamped(3_000, 600)
    ck got.len == 3
    ck got.len == 3 and got[0][1] == got[1][1] and got[1][1] == got[2][1]
    # Timed on handling, the three were 1.2 s apart.
    ck got.len == 3 and got[0][1] > 0

  test "keys written apart carry their own stamps":
    let (d, w) = pipeDriver()
    w.put("a")
    let first = d.stamped(200, 0)
    os.sleep(300)
    w.put("b")
    let second = d.stamped(200, 0)
    ck first.len == 1 and second.len == 1
    ck first.len == 1 and second.len == 1 and second[0][1] - first[0][1] >= 250

  test "a stamp is when the key arrived, not when a stalled loop got to it":
    # The input reader (`inputReaderLoop`) stamps each read as it returns.
    # The loop takes the first Escape, then stalls for 1.4 s while two more
    # arrive 200 ms apart: they carry their arrival, so the three span about
    # 400 ms and are the recovery chord (Extensibility-Model §11.7.6). A
    # stamp taken when the loop came back would put them 1.4 s after the
    # first.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let first = d.stamped(400, 0)
    ck first.len == 1
    os.sleep(200)
    w.put("\x1b")
    os.sleep(200)
    w.put("\x1b")
    os.sleep(1_000)
    let rest = d.stamped(600, 0)
    ck rest.len == 2
    if first.len == 1 and rest.len == 2:
      checkpoint "stamps: " & $first[0][1] & " " & $rest[0][1] & " " & $rest[1][1]
      ck rest[0][1] - first[0][1] >= 150
      ck rest[1][1] - first[0][1] < 1_000

  test "a burst read while handling an interrupt keeps every key, and finds the interrupt":
    # `absorbInterruptByte` reads the whole burst onto the driver's buffer;
    # the `q` at its end must still end the wait, and the keys before it are
    # queued for the loop in order.
    let (d, w) = pipeDriver()
    w.put("abq")
    # As its caller does: only once the input is readable (`inputFd`).
    var waited = 0
    while not d.inputPending() and waited < 2_000:
      os.sleep(10)
      waited += 10
    ck d.absorbInterruptByte()
    ck d.events(200) == @["a", "b", "q"]

suite "a terminal's answer behind a held ESC":
  # A DECRQSS answer, as libvterm (and xterm) write it for the start-up
  # round's SGR query.
  const answer = "\x1bP1$r48:2:1:2:3m\x1b\\"

  test "an answer waiting behind a lone ESC is one token, however late the reader":
    # The `ESC` was read alone, the rest of the answer arrived while the loop
    # was busy. Declared the `Esc` key, `P1$r48:2:1:2:3m` was typed into an
    # Edit-mode document (measured under load).
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let held = d.nextEvent(20)
    ck held.kind == dekIdle
    w.put(answer[1 .. ^1])
    os.sleep(int(EscDelayMs) * 3)
    let first = d.nextEvent(20)
    checkpoint("late event " & $first.kind & " " & first.token.escape)
    ck first.kind == dekToken
    ck first.token == answer
    ck isStringToken(first.token)
    let (none, _) = d.nextToken(150)
    ck none == ""

  test "Esc, then P and a key that begins no answer, into a busy loop: Esc, P, the key":
    # The same shape typed by a user — Vim's Esc, then `P` (paste before) —
    # is NOT an answer: no byte after the introducer begins one.
    let (d, w) = pipeDriver()
    w.put("\x1b")
    let held = d.nextEvent(20)
    ck held.kind == dekIdle
    w.put("Pq")
    os.sleep(int(EscDelayMs) * 3)
    var got: seq[string] = @[]
    for _ in 0 ..< 3:
      let (t, _) = d.nextToken(150)
      got.add t
    checkpoint("tokens " & $got)
    ck got == @[$Esc, "P", "q"]

  test "the start-up round's bound runs out after an answer's ESC: the answer is still one token":
    # The round is bounded and checks its deadline before each byte, so it
    # could stop holding the answer's `ESC` alone. The rest arrives after it
    # and the loop comes back late: nothing of the answer may be typed.
    var input, output: array[2, cint]
    doAssert pipe(input) == 0
    doAssert pipe(output) == 0
    let d = newTerminalDriver(caps(), inFd = input[0], outFd = output[1])
    input[1].put("\x1b")
    let probe = d.runStartupProbe(
      initTerminalEnv(term = "xterm-256color", lang = "en_US.UTF-8"),
      initCapabilityFlags(), timeoutMs = 30)
    ck not probe.answered
    input[1].put(answer[1 .. ^1])
    os.sleep(int(EscDelayMs) * 3)
    let first = d.nextEvent(20)
    checkpoint("first event " & $first.kind & " " & first.token.escape)
    ck first.kind == dekToken
    ck first.token == answer
    let (none, _) = d.nextToken(150)
    ck none == ""

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS > 0
