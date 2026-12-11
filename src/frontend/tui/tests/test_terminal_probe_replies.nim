## test_terminal_probe_replies.nim — Tier 1. How `host/terminal_probe.nim`
## READS the terminal's answers and where its round meets an edge, through
## the module's exported pure procs, fed the byte strings a terminal writes.
## No terminal, no process, no clock.
##
## `test_plat46_terminal_probe.nim` and `test_plat71_terminal_round.nim` assert
## the round and the reply reader over the common cases. This suite asserts
## the promises they do not reach, each quoted from the module's doc comments:
##
##   * `isReplyToken` — "an OSC, DCS **or APC** string … No key produces any
##     of these": kitty's graphics answer (`ESC _ G … ST`) is consumed as a
##     reply by `isReplyTokenFor` and `noteReply`, and claims nothing.
##   * `noteReply`, DECRQM 1016 — "`CSI ? 1016 ; Ps $ y`: 1 set, 2 reset,
##     **3 permanently set — the mode is known**; 0 not recognised, 4
##     permanently reset" — and `mouseMetricsOf` selects SGR-pixel reports
##     for each of 1, 2 and 3.
##   * `cprFallbackDue` — "the round asked DECXCPR and not one marked answer
##     arrived": a round that asked NO width probe (a terminal under
##     `MinProbeColumns`) is owed no plain-CPR fallback.
##   * `MinProbeColumns` — "on a terminal **narrower than** this the width
##     probe is skipped": a terminal exactly three columns wide is probed.
##   * `queriesFor` — "no 24-bit query when a flag decided the depth … which
##     also keeps the DECRQSS probe's own 24-bit SGR out of a byte stream":
##     `--no-color` is such a flag.
##   * `applyTmuxFacts` — "One `display -p` line — the `TmuxFormats` values,
##     tab-separated — into the probe", tmux's own facts "known whether or not
##     a client is attached", the client's only when one is.
##   * `replyWindowOpen` — "Whether a late reply can still arrive: the fence
##     has not, and the window has not closed."
##   * `rememberAnswers` — "a session the terminal did not answer remembers
##     nothing".
##
## ## Where the expected values come from
##
## The reply strings are the byte sequences those protocols define (kitty's
## graphics protocol answer, DECRQM, DA1, CSI 16 t's `CSI 6 ; h ; w t`, tmux's
## tab-separated `display -p` line); the expected queries are written out from
## the module header's list (XTGETTCAP `RGB`/`Tc` hex-encoded as `524742;5463`,
## DECRQSS `$ q m`, the probe SGR `48:2:1:2:3`) and from `widthProbeBytes`'s
## doc (each probe at `CSI 1 ; 1 H`, a cursor report query after it, the row
## erased, all inside DEC 2026). None is read back from the module.
##
## ## State
##
## Only `rememberAnswers` touches anything outside the process: it writes the
## terminal cache under the state root. That test points the root at a fresh
## temporary directory through `CODETRACER_TUI_LAYOUT_DIR` (which
## `nativeStateRoot` honours first), asserts the cache path is inside it,
## restores the variable and removes the directory.
##
## Templates, not procs, for anything that calls `check`.

import std/[os, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import ../host/terminal_cache
import ../host/terminal_probe

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 121

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Da1Answer = "\x1b[?62;22c"
    ## A DA1 report (VT220 with ANSI colour): the round's fence.
  StateRootVar = "CODETRACER_TUI_LAYOUT_DIR"
    ## `native_state.NativeStateDirEnvVar`, spelt out: the override of the
    ## whole state root, which the terminal cache lives under.

let utf8Env = initTerminalEnv(term = "xterm-256color", lang = "en_US.UTF-8")

suite "terminal_probe Tier 1: reading the terminal's answers":

  test "an APC string is a terminal's answer, as an OSC or a DCS string is":
    # kitty's graphics protocol answers in APC: `ESC _ G i=31 ; OK ESC \`. A
    # reader that knew only OSC and DCS would hand it to the keymap as Alt+_
    # followed by typing.
    let apc = "\x1b_Gi=31;OK\x1b\\"
    ck isReplyToken(apc)
    ck TerminalProbe(attempted: true).isReplyTokenFor(apc)
    var p = TerminalProbe()
    ck noteReply(p, apc)
    # CONSUMED, AND CLAIMS NOTHING: the round is marked as attempted and no
    # capability field moves.
    ck p == TerminalProbe(attempted: true)
    # The other two string kinds the doc names, through the same calls.
    for reply in ["\x1b]11;rgb:1e1e/1e1e/2e2e\x1b\\",
                  "\x1bP>|kitty(0.44.0)\x1b\\"]:
      ck isReplyToken(reply)
      var q = TerminalProbe()
      ck noteReply(q, reply)
      ck q.attempted
    # KEYS ARE NOT ANSWERS, through the same calls: `_` typed alone, an
    # arrow, an Alt chord.
    for key in ["_", "\x1b[A", "\x1bp"]:
      ck not isReplyToken(key)
      var k = TerminalProbe()
      ck not noteReply(k, key)
      ck not k.attempted

  test "DECRQM 1016: Ps 1, 2 and 3 say the terminal knows SGR-pixel reports, 0 and 4 do not":
    # The answer is `CSI ? 1016 ; Ps $ y`. Every one is a reply; whether the
    # mode is KNOWN — and so whether `?1016h` makes the reports pixels — is
    # 1 (set), 2 (reset) or 3 (permanently set).
    for (ps, known) in [(0, false), (1, true), (2, true), (3, true),
                        (4, false)]:
      checkpoint("CSI ? 1016 ; " & $ps & " $ y")
      var p = TerminalProbe()
      ck noteReply(p, "\x1b[?1016;" & $ps & "$y")
      ck p.pixelMouseAnswered
      ck p.pixelMouse == known
    # WHAT IT DECIDES: a terminal whose mode is permanently set, and which
    # said its cell is 10 x 20 px (`CSI 6 ; 20 ; 10 t`), gets SGR-pixel
    # reports mapped through that cell…
    var permanent = TerminalProbe()
    ck noteReply(permanent, "\x1b[?1016;3$y")
    ck noteReply(permanent, "\x1b[6;20;10t")
    ck mouseMetricsOf(permanent, mouseOn = true) ==
       MouseMetrics(pixels: true, cellW: 10.0, cellH: 20.0, measured: true)
    # …and one whose mode is permanently RESET, with the same cell, gets
    # cell reports through the same call.
    var permanentlyReset = TerminalProbe()
    ck noteReply(permanentlyReset, "\x1b[?1016;4$y")
    ck noteReply(permanentlyReset, "\x1b[6;20;10t")
    ck mouseMetricsOf(permanentlyReset, mouseOn = true) ==
       MouseMetrics(pixels: false, cellW: 10.0, cellH: 20.0, measured: true)

  test "a round that asked no width probe is owed no plain-CPR fallback":
    # The plain-CPR fallback round (`cprFallbackDue`'s doc) is for a terminal
    # that was ASKED for marked cursor reports and answered none of them. A
    # terminal two columns wide is asked none (`MinProbeColumns`), so its
    # fence leaves nothing to ask again — a fallback there would be a second
    # fence wait for nothing.
    #
    # The probes as `runStartupProbe` builds them.
    var narrow = TerminalProbe(attempted: true,
                               cprExpected: cprCountFor(utf8Env, 2),
                               cprMarked: cprMarkedFor(utf8Env))
    ck narrow.cprExpected == 0
    ck narrow.cprMarked
    ck noteReply(narrow, Da1Answer)
    ck narrow.answered
    ck narrow.cprAnswers.len == 0
    ck not narrow.cprFallbackDue
    # THE POSITIVE TWIN, through the same calls: eighty columns, six marked
    # reports asked, none answered by the fence — the fallback is due.
    var wide = TerminalProbe(attempted: true,
                             cprExpected: cprCountFor(utf8Env, 80),
                             cprMarked: cprMarkedFor(utf8Env))
    ck wide.cprExpected == 6
    ck noteReply(wide, Da1Answer)
    ck wide.cprAnswers.len == 0
    ck wide.cprFallbackDue

  test "a terminal exactly three columns wide still gets the width probe":
    # "On a terminal NARROWER than this the width probe is skipped": three
    # columns is not narrower than three.
    ck MinProbeColumns == 3
    # The whole probe, written out from `widthProbeBytes`'s doc: inside a DEC
    # 2026 bracket, each of the six `WidthProbe` probes printed at the
    # top-left with a plain cursor report query (`CSI 6 n`) after it, then
    # the row erased.
    let plainProbe = "\x1b[?2026h" &
      "\x1b[1;1H…\x1b[6n" &
      "\x1b[1;1H▕\x1b[6n" &
      "\x1b[1;1H\u{1FB87}\x1b[6n" &
      "\x1b[1;1H⏮\x1b[6n" &
      "\x1b[1;1H中\x1b[6n" &
      "\x1b[1;1H\u{1F469}\u{200D}\u{1F4BB}\x1b[6n" &
      "\x1b[1;1H\x1b[2K\x1b[?2026l"
    ck widthProbeBytes(3) == (plainProbe, 6)
    ck widthProbeBytes(3, marked = true)[0].count("\x1b[?6n") == 6
    ck cprCountFor(utf8Env, 3) == 6
    # …and so the round a three-column terminal is sent asks DECXCPR six
    # times, before its fence.
    let round3 = queriesFor(initCapabilityFlags(), utf8Env, 3)
    ck round3.count("\x1b[?6n") == 6
    ck round3.endsWith("\x1b[c")
    # TWO COLUMNS IS NARROWER: no probe, no report owed — through the same
    # calls, and the round still ends with its fence.
    ck widthProbeBytes(2) == ("", 0)
    ck cprCountFor(utf8Env, 2) == 0
    let round2 = queriesFor(initCapabilityFlags(), utf8Env, 2)
    ck round2.count("\x1b[?6n") == 0
    ck round2.endsWith("\x1b[c")

  test "--no-color decides the depth: no 24-bit question and no 24-bit SGR":
    # With no flag, the depth is a question: XTGETTCAP for `RGB` and `Tc`,
    # and DECRQSS after the probe's 24-bit background `48:2:1:2:3`.
    let asked = queriesFor(initCapabilityFlags())
    ck asked.contains("\x1bP+q524742;5463\x1b\\")
    ck asked.contains("\x1b[48:2:1:2:3m")
    ck asked.contains("\x1bP$qm\x1b\\")
    # `--no-color` answered it: monochrome. No 24-bit query is asked, and no
    # 24-bit SGR enters the stream of a user who asked for no colour at all.
    let mono = queriesFor(initCapabilityFlags(noColor = true))
    ck not mono.contains("\x1bP+q")
    ck not mono.contains("48:2")
    ck not mono.contains("\x1bP$qm")
    # The rest of the round is still asked through the same call: the
    # background (the mode is not pinned), and the fence last.
    ck mono.contains("\x1b]11;?\x1b\\")
    ck mono.endsWith("\x1b[c")
    # `--theme=plain` reaches the same rung by another door, and asks the
    # same nothing.
    let plain = queriesFor(initCapabilityFlags(theme = utPlain,
                                               themePinned = true))
    ck not plain.contains("\x1bP+q")
    ck not plain.contains("48:2")
    ck plain.endsWith("\x1b[c")

  test "a complete tmux display line fills every tmux fact":
    # The format `startTmuxQuery` asks for: the ten `TmuxFormats`, in order,
    # tab-separated — the order the lines below are written in.
    ck TmuxFormats.len == 10
    ck tmuxFormatString() ==
       "#{client_termfeatures}\t#{client_termname}\t#{client_termtype}\t" &
       "#{client_utf8}\t#{version}\t#{allow-passthrough}\t#{set-clipboard}\t" &
       "#{extended-keys}\t#{focus-events}\t#{mouse}"
    # AN ATTACHED CLIENT: all ten values, as `tmux display -p` prints them
    # (with its newline).
    var attached = TerminalProbe()
    applyTmuxFacts(attached,
                   "256,RGB,title,extkeys\txterm-kitty\tkitty(0.44.0)\t1\t" &
                   "3.6a\ton\texternal\ton\ton\ton\n")
    ck attached.tmuxVersion == "3.6a"
    ck attached.tmuxPassthrough == "on"
    ck attached.tmuxSetClipboard == "external"
    ck attached.tmuxExtendedKeys == "on"
    ck attached.tmuxFocusEvents == "on"
    ck attached.tmuxMouse == "on"
    ck attached.tmuxQueried
    ck attached.tmuxClientTerm == "xterm-kitty"
    ck attached.tmuxClientTermType == "kitty(0.44.0)"
    ck attached.tmuxClientUtf8 == "1"
    # `RGB` in the client's features: tmux passes 24-bit colour through.
    ck attached.tmuxRgb
    ck attached.truecolorVia == "tmux"
    # A DETACHED SERVER: ten values, the client's four empty. tmux's own
    # facts are known; nothing is claimed about a client that is not there.
    var detached = TerminalProbe()
    applyTmuxFacts(detached, "\t\t\t\t3.6a\toff\toff\toff\toff\toff\n")
    ck detached.tmuxVersion == "3.6a"
    ck detached.tmuxPassthrough == "off"
    ck detached.tmuxMouse == "off"
    ck not detached.tmuxQueried
    ck not detached.tmuxRgb
    ck detached.tmuxClientTerm == ""
    # A LINE OF NINE VALUES is not this format — each value is read by its
    # position — so nothing at all is taken from it.
    var short = TerminalProbe()
    applyTmuxFacts(short, "RGB\txterm-kitty\tkitty(0.44.0)\t1\t3.6a\ton\t" &
                          "external\ton\ton\n")
    ck short == TerminalProbe()

  test "the reply window is open until the fence, and no longer than ReplyWindowMs":
    ck ReplyWindowMs == 3000
    # A ROUND WRITTEN AT 1000 ms AND NOT YET FENCED: a slow terminal's late
    # replies are still replies, up to the window's end.
    let waiting = TerminalProbe(attempted: true)
    ck replyWindowOpen(waiting, 1000, 1100)
    ck replyWindowOpen(waiting, 1000, 3999)
    # …and not from `ReplyWindowMs` after the write.
    ck not replyWindowOpen(waiting, 1000, 4000)
    # THE FENCE ARRIVED and nothing else is owed: nothing more can arrive.
    var fenced = TerminalProbe(attempted: true)
    ck noteReply(fenced, Da1Answer)
    ck not replyWindowOpen(fenced, 1000, 1100)
    # NO ROUND WAS WRITTEN: nothing can arrive at all.
    ck not replyWindowOpen(TerminalProbe(), 1000, 1100)

  test "a session the terminal never answered remembers nothing":
    let dir = createTempDir("ct-terminal-probe-replies-", "")
    let hadRoot = existsEnv(StateRootVar)
    let savedRoot = getEnv(StateRootVar)
    putEnv(StateRootVar, dir)
    try:
      ck dirExists(dir)
      let cacheFile = dir / "terminal-profiles.json"
      # THE CACHE IS THIS TEST'S, never the user's.
      ck terminalCachePath() == cacheFile
      # A SILENT TERMINAL: the round was written and nothing came back.
      let silent = StartupNegotiation(
        env: utf8Env, flags: initCapabilityFlags(),
        probe: TerminalProbe(attempted: true, cprExpected: 6,
                             cprMarked: true),
        useCache: true, cacheReadable: true,
        cacheKey: "xterm-256color||||local|utf8")
      silent.rememberAnswers()
      ck not silent.cacheWritten
      ck silent.cacheEntries.len == 0
      ck not fileExists(cacheFile)
      # THE POSITIVE TWIN, through the same call: the same session once its
      # terminal answered — six marked reports, then the fence.
      var probe = TerminalProbe(attempted: true, cprExpected: 6,
                                cprMarked: true)
      for report in ["\x1b[?1;2R", "\x1b[?1;2R", "\x1b[?1;2R",
                     "\x1b[?1;3R", "\x1b[?1;3R", "\x1b[?1;3R", Da1Answer]:
        ck noteReply(probe, report)
      ck probe.answered
      let answered = StartupNegotiation(
        env: utf8Env, flags: initCapabilityFlags(), probe: probe,
        useCache: true, cacheReadable: true,
        cacheKey: "xterm-256color||||local|utf8")
      answered.rememberAnswers()
      ck answered.cacheWritten
      ck answered.cacheMessage == ""
      ck fileExists(cacheFile)
      # What it remembered is THIS session's: its key, and the widths its six
      # reports measured (column - 1), in probe order.
      let loaded = loadTerminalCache()
      ck loaded.readable
      ck loaded.entries.len == 1
      for entry in loaded.entries:
        ck entry.key == "xterm-256color||||local|utf8"
        ck @(entry.widths) == @[1, 1, 1, 2, 2, 2]
    finally:
      if hadRoot:
        putEnv(StateRootVar, savedRoot)
      else:
        delEnv(StateRootVar)
      removeDir(dir)
    ck existsEnv(StateRootVar) == hadRoot
    ck not dirExists(dir)

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
