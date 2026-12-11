## test_host_terminal_env.nim — Tier 1. The READING half of capability
## negotiation: `host/capabilities.nim`.
##
## ## What this suite asserts, and which promises it holds the file to
##
## `host/capabilities.nim` is, in its header's words, "a list of `getEnv` calls
## and one `isatty`, in one function, feeding
## `app/theme/capabilities.resolveCapabilities`". The DECISION is swept in
## `app/tests/test_capability_resolution.nim` over constructed `TerminalEnv`
## values; nothing there can see the reading, because a constructed value
## never passes through `readTerminalEnv`. This suite is the reading's own:
##
##   * `readTerminalEnv` — "Every variable capability resolution reads" — puts
##     each variable into ITS OWN `TerminalEnv` field (the field docs of
##     `app/theme/capabilities.TerminalEnv`: `term` is `$TERM`, `colorterm`
##     `$COLORTERM`, the locale triple `LC_ALL` / `LC_CTYPE` / `LANG`, `tmux`
##     `$TMUX`, `sty` `$STY`, the `CODETRACER_TUI_*` overrides, `accessible`
##     `$ACCESSIBLE`, …), and an unset one reads as "";
##   * "plus whether `fd` is a tty": `isTty` is true on a terminal and false on
##     a pipe (`TerminalEnv.isTty`: "False for a pipe, a CI log or `nohup`");
##   * `negotiateCapabilities(flags, fd)` — "THE call the entrypoint makes" —
##     resolves with the CALLER'S flags (`CapabilityFlags`: a pinned
##     `--theme` records `themeFrom == csFlag`, `--no-mouse` `mouseFrom ==
##     csFlag`) on the descriptor it is given;
##   * and the reading feeds the decision: on a real terminal descriptor,
##     `NO_COLOR` floors the colours (https://no-color.org, as
##     `TerminalEnv.noColor`'s doc cites it), `COLORTERM=truecolor` claims
##     24-bit (`TerminalEnv.colorterm`), `LC_ALL` overrides `LC_CTYPE` (the
##     POSIX precedence the locale triple's doc states), `ACCESSIBLE` turns the
##     screen-reader mode on (`TerminalEnv.accessible`) and `$TMUX` / `$STY`
##     name the multiplexer (`TerminalIdentity.via`).
##
## ## The expected values are this file's own
##
## Every expected value is a literal written here from the documentation
## quoted above, never something the subject computed: the variable-to-field
## table is `fieldsByVariable` below, stated once and swept in both
## directions (every variable set to a value no other variable has, then every
## variable unset), so a field filled from the wrong variable, from a fixed
## string, or not at all holds the wrong text.
##
## ## Hermetic: the process environment is saved, cleared and restored
##
## Each case that reads the environment runs inside `withTerminalEnvironment`,
## which saves every variable `readTerminalEnv` reads, unsets them all, sets
## only the ones the case names, and restores the saved values in a `finally`,
## so the result does not depend on the runner's own `TERM` or locale and the
## runner's environment is the same afterwards. Descriptors are in-process: a
## `pipe(2)` for "not a terminal", and a pseudo-terminal pair opened with
## `posix_openpt` / `grantpt` / `unlockpt` / `ptsname` for "a terminal". No
## process is spawned and every descriptor is closed. A host that cannot open
## a pseudo-terminal FAILS the cases that need one, by name; nothing skips.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test`
## template injects into its own scope; inside a `proc` it is invisible and a
## failed check still prints `[OK]`. Every helper here that calls `ck` is a
## `template`; the `proc`s return values and check nothing.

import std/[os, posix, unittest]
import ../../../common/assertion_tally

import ../host/capabilities

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 109

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# The documented variable-to-field table. Values only; nothing here checks.
# ---------------------------------------------------------------------------

const DocumentedVariableCount = 29
  ## How many environment variables `TerminalEnv`'s field docs name: `TERM`,
  ## `COLORTERM`, `TERM_PROGRAM`, the locale triple, `NO_COLOR`, `COLORFGBG`,
  ## `TMUX`, `TERM_PROGRAM_VERSION`, the eight terminals' own markers, `STY`
  ## and `ZELLIJ`, the two SSH variables, the six `CODETRACER_TUI_*`
  ## overrides and `ACCESSIBLE`. Asserted as a NUMBER so a table that lost a
  ## row cannot sweep fewer variables quietly.

proc fieldsByVariable(env: TerminalEnv): seq[(string, string)] =
  ## `(variable, the field that must hold it)`, in the order `TerminalEnv`
  ## documents its fields. THE ORACLE: written from the field docs, not read
  ## off the subject.
  @[("TERM", env.term), ("COLORTERM", env.colorterm),
    ("TERM_PROGRAM", env.termProgram), ("LC_ALL", env.lcAll),
    ("LC_CTYPE", env.lcCtype), ("LANG", env.lang),
    ("NO_COLOR", env.noColor), ("COLORFGBG", env.colorFgBg),
    ("TMUX", env.tmux), ("TERM_PROGRAM_VERSION", env.termProgramVersion),
    ("VTE_VERSION", env.vteVersion), ("KONSOLE_VERSION", env.konsoleVersion),
    ("KITTY_WINDOW_ID", env.kittyWindowId),
    ("WEZTERM_EXECUTABLE", env.weztermExecutable),
    ("ALACRITTY_WINDOW_ID", env.alacrittyWindowId),
    ("GHOSTTY_RESOURCES_DIR", env.ghosttyResourcesDir),
    ("WT_SESSION", env.wtSession),
    ("TERMINAL_EMULATOR", env.terminalEmulator),
    ("STY", env.sty), ("ZELLIJ", env.zellij),
    ("SSH_CONNECTION", env.sshConnection), ("SSH_TTY", env.sshTty),
    ("CODETRACER_TUI_GLYPHS", env.ctGlyphs),
    ("CODETRACER_TUI_MODERN_UNICODE", env.ctModernUnicode),
    ("CODETRACER_TUI_AMBIGUOUS_WIDTH", env.ctAmbiguousWidth),
    ("CODETRACER_TUI_COLORS", env.ctColors),
    ("CODETRACER_TUI_PROBE", env.ctProbe),
    ("CODETRACER_TUI_SCREEN_READER", env.ctScreenReader),
    ("ACCESSIBLE", env.accessible)]

proc terminalEnvVariables(): seq[string] =
  ## The variable names of the table above: what a case saves, clears and
  ## restores.
  for (variable, _) in fieldsByVariable(TerminalEnv()):
    result.add variable

proc sentinelOf(variable: string): string =
  ## A value no other variable is given, so a field that holds it can only
  ## have been filled from `variable`. Not `linux`, so `readTerminalEnv`
  ## leaves the Speakup sysfs file alone.
  "sentinel-value-of-" & variable

# ---------------------------------------------------------------------------
# The environment, saved and restored around a case.
# ---------------------------------------------------------------------------

type SavedVariable = object
  name: string
  present: bool
  value: string

proc saveVariables(names: seq[string]): seq[SavedVariable] =
  for name in names:
    result.add SavedVariable(name: name, present: existsEnv(name),
                             value: getEnv(name))

proc restoreVariables(saved: seq[SavedVariable]) =
  ## Puts every saved variable back as it was: its old value, or unset.
  for s in saved:
    if s.present:
      putEnv(s.name, s.value)
    else:
      delEnv(s.name)

template withTerminalEnvironment(settings: seq[(string, string)];
                                 body: untyped) =
  ## Runs `body` with every variable `readTerminalEnv` reads UNSET except the
  ## ones `settings` names, and restores the process's own values afterwards
  ## whatever `body` did. A name in `settings` outside the table is saved and
  ## restored too.
  block:
    var touched = terminalEnvVariables()
    for (name, _) in settings:
      touched.add name
    let saved = saveVariables(touched)
    try:
      for name in terminalEnvVariables():
        delEnv(name)
      for (name, value) in settings:
        putEnv(name, value)
      body
    finally:
      restoreVariables(saved)

# ---------------------------------------------------------------------------
# Descriptors. In-process, closed by the case that opened them.
# ---------------------------------------------------------------------------

proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}

type PtyPair = object
  master, slave: cint
  error: string
    ## "" when both ends are open; else the step that failed and why.

proc openPtyPair(): PtyPair =
  ## A pseudo-terminal pair in THIS process: the master from `posix_openpt`,
  ## the slave opened by the name `ptsname` gives (with `O_NOCTTY`, so it
  ## never becomes this process's controlling terminal). Nothing is spawned.
  result = PtyPair(master: posix_openpt(O_RDWR or O_NOCTTY), slave: -1)
  if result.master < 0:
    result.error = "posix_openpt: " & $strerror(errno)
  elif grantpt(result.master) != 0 or unlockpt(result.master) != 0:
    result.error = "grantpt/unlockpt: " & $strerror(errno)
  else:
    let name = ptsname(result.master)
    if name.isNil:
      result.error = "ptsname: " & $strerror(errno)
    else:
      result.slave = posix.open(name, O_RDWR or O_NOCTTY)
      if result.slave < 0:
        result.error = "open(" & $name & "): " & $strerror(errno)

proc closeFd(fd: cint) =
  if fd >= 0:
    discard posix.close(fd)

proc closePtyPair(pair: PtyPair) =
  closeFd(pair.slave)
  closeFd(pair.master)

proc openPipe(): (cint, cint) =
  ## `(read end, write end)` of a fresh pipe; `(-1, -1)` when none opened.
  var fds: array[0 .. 1, cint]
  if pipe(fds) == 0: (fds[0], fds[1]) else: (cint(-1), cint(-1))

suite "host/capabilities: reading the terminal's environment":

  test "readTerminalEnv puts each variable in its own field, and an unset one reads as empty":
    # THE SWAP-AND-DROP SWEEP. Every variable the table names is given a value
    # no other variable has. A field filled from a NEIGHBOUR's variable (TERM
    # and COLORTERM exchanged, LC_ALL and LC_CTYPE exchanged, TMUX read from
    # STY) holds the neighbour's sentinel; a field that stopped being read
    # (NO_COLOR, ACCESSIBLE) holds "". Either is a mismatch on its own line.
    #
    # The descriptor is a pipe, so nothing here depends on the runner's
    # stdout; `isTty` is the next case's subject.
    let variables = terminalEnvVariables()
    checkpoint("variables in the documented table: " & $variables.len)
    ck variables.len == DocumentedVariableCount
    var everyVariable: seq[(string, string)] = @[]
    for variable in variables:
      everyVariable.add (variable, sentinelOf(variable))
    let (readEnd, writeEnd) = openPipe()
    ck readEnd >= 0
    ck writeEnd >= 0
    try:
      withTerminalEnvironment(everyVariable):
        let fields = fieldsByVariable(readTerminalEnv(writeEnd))
        ck fields.len == DocumentedVariableCount
        for (variable, value) in fields:
          if value != sentinelOf(variable):
            checkpoint(variable & " reached its field as `" & value & "`")
          ck value == sentinelOf(variable)
      # THE TWIN, through the same call: with every variable unset, every
      # field is "" — so the sentinels above were read from the environment,
      # and no field has a default of its own. An empty `TERM` matters in
      # particular: `isDumbTerminal` folds it into `dumb` on purpose.
      withTerminalEnvironment(newSeq[(string, string)]()):
        let fields = fieldsByVariable(readTerminalEnv(writeEnd))
        ck fields.len == DocumentedVariableCount
        for (variable, value) in fields:
          if value != "":
            checkpoint(variable & " is unset but its field holds `" & value &
                       "`")
          ck value == ""
    finally:
      closeFd(readEnd)
      closeFd(writeEnd)

  test "isTty is true on a pseudo-terminal and false on a pipe":
    # "plus whether `fd` is a tty", for the descriptor GIVEN — not for stdout.
    # Both directions through the same call: an inverted test reports a pipe
    # (a CI log) as a terminal and a real terminal as a pipe, and only one of
    # the two halves below would catch each half of that.
    let pty = openPtyPair()
    checkpoint("pseudo-terminal: " & (if pty.error.len > 0: pty.error
                                      else: "open"))
    ck pty.error == ""
    ck pty.slave >= 0
    let (readEnd, writeEnd) = openPipe()
    ck readEnd >= 0
    ck writeEnd >= 0
    try:
      ck readTerminalEnv(pty.slave).isTty
      ck not readTerminalEnv(writeEnd).isTty
      ck not readTerminalEnv(readEnd).isTty
    finally:
      closePtyPair(pty)
      closeFd(readEnd)
      closeFd(writeEnd)

  test "negotiateCapabilities resolves with the caller's flags, not the defaults":
    # THE ENTRYPOINT'S CALL. `CapabilityFlags` is what `app/cli.nim` parsed
    # from the command line; a negotiation that resolved with
    # `initCapabilityFlags()` instead would ignore every flag the user typed.
    # Each flag below leaves a mark the default cannot: `--theme=light`
    # (pinned) records `themeFrom == csFlag` and selects the Light mode
    # `bsFlag`; `--palette=terminal` is carried as given; `--no-mouse` and
    # `--no-color` record `csFlag` on their axes ("Every axis below states its
    # flag arm first and records `csFlag`").
    #
    # On a PIPE, so the case holds on any runner: there the terminal floors
    # mouse and colour by itself, and only the SOURCE tells a flag from the
    # floor — which is exactly what is asserted.
    let (readEnd, writeEnd) = openPipe()
    ck readEnd >= 0
    ck writeEnd >= 0
    try:
      withTerminalEnvironment(@[("TERM", "xterm-256color"),
                                ("COLORTERM", "truecolor"),
                                ("LANG", "en_US.UTF-8")]):
        let flagged = negotiateCapabilities(
          initCapabilityFlags(noColor = true, noMouse = true, theme = utLight,
                              themePinned = true, palette = pkTerminal),
          writeEnd)
        checkpoint("with the flags: " & describe(flagged))
        ck flagged.theme == utLight
        ck flagged.themeFrom == csFlag
        ck flagged.mode == dmLight
        ck flagged.modeFrom == bsFlag
        ck flagged.palette == pkTerminal
        ck not flagged.mouse
        ck flagged.mouseFrom == csFlag
        ck flagged.colors == cdMonochrome
        ck flagged.colorsFrom == csFlag
        # THE TWIN: the same descriptor and environment with no flag given.
        # Every source above changes, so each `csFlag` was the flag's doing.
        let unflagged = negotiateCapabilities(initCapabilityFlags(), writeEnd)
        checkpoint("without flags: " & describe(unflagged))
        ck unflagged.theme == utDark
        ck unflagged.themeFrom == csDefault
        ck unflagged.mode == dmDark
        ck unflagged.modeFrom == bsDefault
        ck unflagged.palette == pkDesign
        ck not unflagged.mouse
        ck unflagged.mouseFrom == csEnvironment
        ck unflagged.colors == cdMonochrome
        ck unflagged.colorsFrom == csEnvironment
    finally:
      closeFd(readEnd)
      closeFd(writeEnd)

  test "on a terminal, what each variable says reaches the negotiated capabilities":
    # THE READING FEEDS THE DECISION. Each arm sets the variables a published
    # rule names and asserts that rule's outcome on a REAL terminal
    # descriptor, next to a twin that differs only in that variable. A
    # variable read into the wrong field, or not read, changes the outcome.
    let pty = openPtyPair()
    checkpoint("pseudo-terminal: " & (if pty.error.len > 0: pty.error
                                      else: "open"))
    ck pty.error == ""
    ck pty.slave >= 0
    let capable = @[("TERM", "xterm-256color"), ("COLORTERM", "truecolor"),
                    ("LANG", "en_US.UTF-8")]
    try:
      # `COLORTERM=truecolor` is the 24-bit claim (`TerminalEnv.colorterm`),
      # and a UTF-8 locale on a terminal that is not the Linux console draws
      # the extended tier (`resolveTier`).
      withTerminalEnvironment(capable):
        let caps = negotiateCapabilities(initCapabilityFlags(), pty.slave)
        checkpoint("capable terminal: " & describe(caps))
        ck caps.colors == cdTrueColor
        ck caps.colorsFrom == csEnvironment
        ck caps.tier == tierExtended
        ck not caps.screenReader
        ck caps.screenReaderFrom == csDefault
        ck caps.identity.via.len == 0
      # https://no-color.org: `NO_COLOR` present and non-empty floors the
      # colours, whatever `COLORTERM` claims.
      withTerminalEnvironment(capable & @[("NO_COLOR", "1")]):
        let caps = negotiateCapabilities(initCapabilityFlags(), pty.slave)
        ck caps.colors == cdMonochrome
        ck caps.colorsFrom == csEnvironment
      # `ACCESSIBLE=1` says a screen reader is listening
      # (`TerminalEnv.accessible`), and the note names that hint
      # (`TerminalCapabilities.screenReaderNote`'s own example).
      withTerminalEnvironment(capable & @[("ACCESSIBLE", "1")]):
        let caps = negotiateCapabilities(initCapabilityFlags(), pty.slave)
        ck caps.screenReader
        ck caps.screenReaderFrom == csEnvironment
        ck caps.screenReaderNote == "ACCESSIBLE=1"
      # POSIX precedence: `LC_ALL` overrides `LC_CTYPE`. `LC_ALL=C` over a
      # UTF-8 `LC_CTYPE` is a C locale, which keeps the ASCII tier when no
      # answer says the terminal decodes UTF-8 …
      withTerminalEnvironment(@[("TERM", "xterm-256color"), ("LC_ALL", "C"),
                                ("LC_CTYPE", "en_US.UTF-8")]):
        ck effectiveLocale(readTerminalEnv(pty.slave)) == "C"
        ck negotiateCapabilities(initCapabilityFlags(),
                                 pty.slave).tier == tierAscii
      # … and the same `LC_CTYPE` with no `LC_ALL` is the UTF-8 locale.
      withTerminalEnvironment(@[("TERM", "xterm-256color"),
                                ("LC_CTYPE", "en_US.UTF-8")]):
        ck effectiveLocale(readTerminalEnv(pty.slave)) == "en_US.UTF-8"
        ck negotiateCapabilities(initCapabilityFlags(),
                                 pty.slave).tier == tierExtended
      # `$TMUX` puts tmux between this process and the terminal, and `$STY`
      # puts screen there (`TerminalIdentity.via`, "the multiplexers between
      # this process and the terminal"); no answer gave a version.
      withTerminalEnvironment(capable & @[("TMUX",
                                           "/tmp/tmux-1000/default,4242,0")]):
        let caps = negotiateCapabilities(initCapabilityFlags(), pty.slave)
        ck caps.identity.via == @["tmux"]
      withTerminalEnvironment(capable & @[("STY", "4242.pts-3.host")]):
        let caps = negotiateCapabilities(initCapabilityFlags(), pty.slave)
        ck caps.identity.via == @["screen"]
    finally:
      closePtyPair(pty)

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
