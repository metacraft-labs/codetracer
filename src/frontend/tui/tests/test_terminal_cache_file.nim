## test_terminal_cache_file.nim — Tier 1. The per-terminal cache file:
## `host/terminal_cache.nim`.
##
## ## What this suite asserts, and which promises it holds the file to
##
## `host/terminal_cache.nim`'s header: the cache is
## `<state root>/terminal-profiles.json`, what is remembered and how it is
## keyed is `app/theme/terminal_profile`'s (pure, with its own suite under
## `app/tests/`), and "this module only reads and writes the file". This
## suite holds the host half:
##
##   * the FILE. A missing file is a first start: it loads as readable, with no
##     entries and no message, and loading creates nothing. A file that exists
##     and is not a cache loads as NOT readable (`CacheLoad.readable`: "False
##     when the file exists and is not a cache — then it is never written
##     over"), is reported, and is "LEFT AS IT IS (the `tui-layout.json`
##     rule)". `saveTerminalCache` ("" on success) writes what
##     `loadTerminalCache` reads back;
##   * the KEY. `cacheKeyOf` is "what the environment says BEFORE any answer"
##     (its doc), assembled by `app/theme/terminal_profile.cacheKey`, which
##     joins with `|` the terminal, the program, the program's version, the
##     multiplexers joined with `+`, `ssh` or `local`, and `utf8` or `other`:
##     it names tmux, screen and zellij, and a session is remote when
##     `SSH_CONNECTION` OR `SSH_TTY` is set (`TerminalIdentity.remote`: "An SSH
##     session (`SSH_CONNECTION` / `SSH_TTY`)");
##   * the ENTRY. `cacheEntryOf` is "What a session that was answered
##     remembers": each DECRQM `Ps` the terminal answered and -1 for one it did
##     not (`CachedProfile`: "DECRQM `Ps`, -1 unanswered"), truecolor when the
##     probe found it OR tmux reported `RGB` for its client (both are live
##     answers: `TerminalProbe.truecolor` and `.tmuxRgb`), and every answered
##     width probe in `WidthProbe` order (`cprAnswers`: "The width each
##     answered probe measured (column − 1), in probe order").
##
## ## The expected values are this file's own
##
## Every key below is a literal assembled by hand from the documented layout,
## every entry a literal `CachedProfile`, every width a literal. Nothing is
## compared with a value the subject computed: a round trip is compared with
## the literal that went in, not with a second call.
##
## ## Hermetic: a temporary state root per case
##
## `terminalCachePath()` is `nativeStateRoot() / "terminal-profiles.json"`, and
## `nativeStateRoot()` honours `CODETRACER_TUI_LAYOUT_DIR` first ("Overrides the
## whole state root"). Each case that touches the file points that variable at
## a fresh `createTempDir`, and restores the variable and removes the directory
## in a `finally`, so no case reads or writes the runner's real state and each
## stands alone (`ct test` runs every case in its own process).
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test`
## template injects into its own scope; inside a `proc` it is invisible and a
## failed check still prints `[OK]`. `withStateRoot` is a `template` for that
## reason; nothing else here is a helper.

import std/[algorithm, json, os, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import ../host/terminal_cache

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 89

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  StateRootVariable = "CODETRACER_TUI_LAYOUT_DIR"
    ## `native_state.nativeStateRoot`'s first source.
  CacheFileName = "terminal-profiles.json"
    ## The header's `<state root>/terminal-profiles.json`.
  Key = "xterm-256color||||local|utf8"
    ## A bare local `xterm-256color` in a UTF-8 locale, in `cacheKey`'s
    ## layout: the key the entry cases file their entries under.

let
  KittyEntry = CachedProfile(
    key: "xterm-kitty||||local|utf8", identityName: "kitty",
    identityVersion: "0.36.4", widths: [1, 1, 1, 2, 2, 2], sync2026: 2,
    grapheme2027: 2, truecolor: true, rttMs: 3, stampSec: 1_765_400_000)
    ## A local kitty that answered everything.
  FootEntry = CachedProfile(
    key: "foot|||tmux|ssh|utf8", identityName: "", identityVersion: "",
    widths: [1, 1, -1, -1, -1, -1], sync2026: 4, grapheme2027: -1,
    truecolor: false, rttMs: 85, stampSec: 1_765_000_000)
    ## foot behind tmux over SSH: two width answers before the reply window
    ## closed, DEC 2026 permanently reset, no DEC 2027 answer, a slow link.

template withStateRoot(root, body: untyped) =
  ## Runs `body` with the state root at a fresh temporary directory, bound to
  ## `root`; restores `CODETRACER_TUI_LAYOUT_DIR` and removes the directory
  ## afterwards, whatever `body` did.
  block:
    let hadRoot = existsEnv(StateRootVariable)
    let previousRoot = getEnv(StateRootVariable)
    let root = createTempDir("ct-terminal-cache-", "")
    try:
      putEnv(StateRootVariable, root)
      body
    finally:
      if hadRoot:
        putEnv(StateRootVariable, previousRoot)
      else:
        delEnv(StateRootVariable)
      removeDir(root)

suite "host/terminal_cache: the terminal-profiles.json file, its key and its entries":

  test "a missing cache file is a first start: readable, no entries, no message":
    # THE FIRST START. No file yet is the normal state, not a failure: the
    # load must say "readable" so that this session's answers are written,
    # and must not report anything. A loader that tried to read the absent
    # file would call it unreadable, and the cache would never be created.
    withStateRoot(root):
      let path = root / CacheFileName
      ck terminalCachePath() == path
      ck not fileExists(path)
      let first = loadTerminalCache()
      checkpoint("missing file: readable=" & $first.readable & ", " &
                 $first.entries.len & " entries, message `" & first.message &
                 "`")
      ck first.readable
      ck first.entries.len == 0
      ck first.message == ""
      # Loading creates nothing: only a save writes the file.
      ck not fileExists(path)
      # THE TWINS, through the same loader at the same path: a file a
      # previous session left IS read (so "no entries" above was the absence),
      # and a file that is not a cache is NOT readable and IS reported (so
      # "readable" and "no message" above were not constants).
      writeFile(path, encodeCache(@[KittyEntry]))
      let remembered = loadTerminalCache()
      ck remembered.readable
      ck remembered.entries == @[KittyEntry]
      ck remembered.message == ""
      writeFile(path, "not a cache\n")
      let foreign = loadTerminalCache()
      ck not foreign.readable
      ck foreign.message.len > 0

  test "a file that is not a cache loads as not readable, is reported, and is left as it is":
    # THE `tui-layout.json` RULE. `readable == false` is what keeps the
    # session from writing its answers over a file it does not understand
    # (`terminal_probe.rememberAnswers` writes only when readable), so a
    # loader that called such a file readable would overwrite it. Three
    # shapes that are not a cache: bytes that are not JSON, a JSON object of
    # another kind, and a JSON document that is not an object at all.
    withStateRoot(root):
      let path = terminalCachePath()
      var shapes = 0
      for foreign in ["{\"profiles\": [", "{\"panes\": [\"source\"]}\n",
                      "[]\n"]:
        writeFile(path, foreign)
        let load = loadTerminalCache()
        checkpoint("`" & foreign.strip & "`: readable=" & $load.readable &
                   ", message `" & load.message & "`")
        ck not load.readable
        ck load.entries.len == 0
        # Reported, naming the file a user would have to look at.
        ck load.message.contains(path)
        # Left as it is, byte for byte.
        ck readFile(path) == foreign
        inc shapes
      ck shapes == 3
      # THE TWIN: a cache whose list is EMPTY is still a cache — readable and
      # unreported — so the refusals above were about the shape, not about
      # the absence of entries.
      let emptyCache = "{\"version\": 1, \"profiles\": []}\n"
      writeFile(path, emptyCache)
      let empty = loadTerminalCache()
      ck empty.readable
      ck empty.entries.len == 0
      ck empty.message == ""
      ck readFile(path) == emptyCache

  test "saveTerminalCache writes what loadTerminalCache reads back":
    # A SAVE THAT REPORTED SUCCESS AND WROTE NOTHING would leave every later
    # start without its remembered answers while nothing complained. So the
    # file must exist after the save, must be a cache document on its own
    # terms (a JSON object with a `profiles` list), and must load back as the
    # exact entries that went in, in order.
    withStateRoot(root):
      let path = terminalCachePath()
      ck not fileExists(path)
      let failure = saveTerminalCache(@[KittyEntry, FootEntry])
      checkpoint("save: `" & failure & "`")
      ck failure == ""
      ck fileExists(path)
      let document = parseJson(readFile(path))
      let profiles = document{"profiles"}
      ck document.kind == JObject
      ck not profiles.isNil and profiles.kind == JArray and profiles.len == 2
      let back = loadTerminalCache()
      ck back.readable
      ck back.message == ""
      ck back.entries == @[KittyEntry, FootEntry]
      # A later save is what the next load reads: the file is replaced, not
      # appended to.
      ck saveTerminalCache(@[FootEntry]) == ""
      ck loadTerminalCache().entries == @[FootEntry]

  test "cacheKeyOf follows the documented layout and names each multiplexer":
    # The key decides whose remembered answers a start reuses. A multiplexer
    # missing from it gives the session inside it the BARE terminal's key, so
    # it would reuse answers the bare terminal gave — answers a different
    # chain of terminals produced.
    let bare = TerminalEnv(term: "xterm-256color", lang: "en_US.UTF-8")
    ck cacheKeyOf(bare) == "xterm-256color||||local|utf8"
    ck cacheKeyOf(TerminalEnv(term: "xterm-256color", termProgram: "WezTerm",
                              termProgramVersion: "20240203-110809-5046fc22",
                              lang: "C.UTF-8")) ==
       "xterm-256color|WezTerm|20240203-110809-5046fc22||local|utf8"
    # The locale part is the EFFECTIVE locale's (LC_ALL over LANG).
    ck cacheKeyOf(TerminalEnv(term: "xterm", lang: "C")) ==
       "xterm||||local|other"
    ck cacheKeyOf(TerminalEnv(term: "xterm", lcAll: "C",
                              lang: "en_US.UTF-8")) == "xterm||||local|other"
    # Each multiplexer, by its own name.
    ck cacheKeyOf(TerminalEnv(term: "tmux-256color",
                              tmux: "/tmp/tmux-1000/default,4242,0",
                              lang: "en_US.UTF-8")) ==
       "tmux-256color|||tmux|local|utf8"
    ck cacheKeyOf(TerminalEnv(term: "screen.xterm-256color",
                              sty: "4242.pts-3.host",
                              lang: "en_US.UTF-8")) ==
       "screen.xterm-256color|||screen|local|utf8"
    let inZellij = TerminalEnv(term: "xterm-256color", zellij: "0",
                               lang: "en_US.UTF-8")
    ck cacheKeyOf(inZellij) == "xterm-256color|||zellij|local|utf8"
    ck cacheKeyOf(inZellij) != cacheKeyOf(bare)
    # Two at once (tmux inside zellij): both named, joined by `+`. The order
    # of the names is not documented, so it is compared as a set.
    let nested = cacheKeyOf(TerminalEnv(term: "tmux-256color",
                                        tmux: "/tmp/tmux-1000/default,4242,0",
                                        zellij: "0",
                                        lang: "en_US.UTF-8")).split('|')
    checkpoint("tmux inside zellij: " & nested.join("|"))
    ck nested.len == 6
    ck sorted(nested[3].split('+')) == @["tmux", "zellij"]

  test "cacheKeyOf keys a session as ssh when SSH_CONNECTION or SSH_TTY is set":
    # EITHER VARIABLE IS AN SSH SESSION (`TerminalIdentity.remote`), so each
    # one alone must move the key off the local terminal's entry. A key that
    # read only SSH_CONNECTION would file a session that carries only SSH_TTY
    # under the local terminal, and reuse the local link's answers over the
    # remote one.
    let local = TerminalEnv(term: "xterm-256color", lang: "en_US.UTF-8")
    var byConnection = local
    byConnection.sshConnection = "203.0.113.7 52144 198.51.100.2 22"
    var byTty = local
    byTty.sshTty = "/dev/pts/3"
    var byBoth = byConnection
    byBoth.sshTty = "/dev/pts/3"
    ck cacheKeyOf(local) == "xterm-256color||||local|utf8"
    ck cacheKeyOf(byConnection) == "xterm-256color||||ssh|utf8"
    ck cacheKeyOf(byTty) == "xterm-256color||||ssh|utf8"
    ck cacheKeyOf(byBoth) == "xterm-256color||||ssh|utf8"

  test "cacheEntryOf files the entry under its key, with the identity and the round trip":
    # The entry is found again only by its key and says who answered; the
    # round trip is remembered when it was measured, and -1 when it was not
    # (`TerminalCapabilities.rttMs`: "-1 unknown"), whatever the field holds.
    let kitty = TerminalCapabilities(
      identity: TerminalIdentity(name: "kitty", version: "0.36.4"))
    let measured = cacheEntryOf("xterm-kitty||||local|utf8",
      TerminalProbe(answered: true, rttMeasured: true, rttMs: 3), kitty)
    ck measured.key == "xterm-kitty||||local|utf8"
    ck measured.identityName == "kitty"
    ck measured.identityVersion == "0.36.4"
    ck measured.rttMs == 3
    let unmeasured = cacheEntryOf(Key,
      TerminalProbe(answered: true, rttMs: 7), TerminalCapabilities())
    ck unmeasured.key == Key
    ck unmeasured.identityName == ""
    ck unmeasured.rttMs == -1

  test "cacheEntryOf remembers each answered DECRQM value, and -1 for an unanswered one":
    # FRAME 0 OF THE NEXT START reads these (`resolveSync` consults
    # `cache.sync2026 >= 0`). A swapped condition would remember -1 for a
    # terminal that answered, and the stale `Ps` field for one that did not.
    # `Ps` 0 ("not recognised") and 4 ("permanently reset") are ANSWERS too
    # (`parseDecrqm`), distinct from no answer.
    let caps = TerminalCapabilities()
    let answered = cacheEntryOf(Key, TerminalProbe(answered: true,
      sync2026Answered: true, sync2026: 2,
      grapheme2027Answered: true, grapheme2027: 1), caps)
    ck answered.sync2026 == 2
    ck answered.grapheme2027 == 1
    let negative = cacheEntryOf(Key, TerminalProbe(answered: true,
      sync2026Answered: true, sync2026: 0,
      grapheme2027Answered: true, grapheme2027: 4), caps)
    ck negative.sync2026 == 0
    ck negative.grapheme2027 == 4
    let silent = cacheEntryOf(Key, TerminalProbe(answered: true), caps)
    ck silent.sync2026 == -1
    ck silent.grapheme2027 == -1
    # A `Ps` left in a field nobody answered is not remembered either.
    let stale = cacheEntryOf(Key, TerminalProbe(answered: true,
      sync2026: 1, grapheme2027: 2), caps)
    ck stale.sync2026 == -1
    ck stale.grapheme2027 == -1

  test "cacheEntryOf remembers truecolor when the probe found it or tmux reported RGB":
    # TWO LIVE ANSWERS say 24-bit: the terminal's own (DECRQSS / XTGETTCAP,
    # `probe.truecolor`) and tmux's `RGB` feature for its client
    # (`probe.tmuxRgb`, which the probe records without setting
    # `truecolor`). Either one is remembered; neither, and a tmux that was
    # asked and reported no `RGB`, are not.
    let caps = TerminalCapabilities()
    ck not cacheEntryOf(Key, TerminalProbe(answered: true), caps).truecolor
    ck cacheEntryOf(Key, TerminalProbe(answered: true, truecolor: true,
                                       truecolorVia: "decrqss"),
                    caps).truecolor
    ck cacheEntryOf(Key, TerminalProbe(answered: true, tmuxQueried: true,
                                       tmuxRgb: true, truecolorVia: "tmux"),
                    caps).truecolor
    ck not cacheEntryOf(Key, TerminalProbe(answered: true, tmuxQueried: true,
                                           tmuxRgb: false),
                        caps).truecolor

  test "cacheEntryOf remembers every answered width probe, in WidthProbe order":
    # The width probe's answers, one per probe, in the order the probes were
    # written (`WidthProbe`). An off-by-one at the end drops the LAST answer
    # (six answered: P6, the grapheme cluster, is lost; three answered: P3
    # is).
    let caps = TerminalCapabilities()
    # `…` narrow, `▕` wide, `🮇` one cell (a Unicode 13 table), `⏮` wide,
    # `中` wide, `👩‍💻` drawn as its two wide halves (no clustering).
    let six = cacheEntryOf(Key, TerminalProbe(answered: true, cprExpected: 6,
      cprAnswers: @[1, 2, 1, 2, 2, 4]), caps)
    let sixExpected: array[WidthProbe, int] = [1, 2, 1, 2, 2, 4]
    for p in WidthProbe:
      if six.widths[p] != sixExpected[p]:
        checkpoint("six answers: " & $p & " remembered as " & $six.widths[p])
      ck six.widths[p] == sixExpected[p]
    # The reply window closed after three: those three, and -1 for the rest.
    let three = cacheEntryOf(Key, TerminalProbe(answered: true, cprExpected: 6,
      cprAnswers: @[1, 2, 1], replyWindowClosed: true), caps)
    let threeExpected: array[WidthProbe, int] = [1, 2, 1, -1, -1, -1]
    for p in WidthProbe:
      if three.widths[p] != threeExpected[p]:
        checkpoint("three answers: " & $p & " remembered as " &
                   $three.widths[p])
      ck three.widths[p] == threeExpected[p]
    # None answered: every probe -1.
    let none = cacheEntryOf(Key, TerminalProbe(answered: true, cprExpected: 6,
      replyWindowClosed: true), caps)
    for p in WidthProbe:
      ck none.widths[p] == -1

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
