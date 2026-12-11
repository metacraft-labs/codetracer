## test_word_wrap_host_config.nim — Tier 1: where the terminal's word-wrap
## default comes from, and what `wireWordWrap` says on the status line.
##
## ## What this suite asserts, and which promises
##
## `host/word_wrap_host.nim`'s header: *"The default is the `editor:` block of
## the configuration file the desktop reads (found as it finds it:
## `window_policy.findUserConfigFile`); in a persistent session the toggles
## remembered in the native state root's `word-wrap` are laid over it …
## A refused document or a bad value is said on the status line and the
## default runs."* And `wireWordWrap`'s own doc comment: *"`configFile` "":
## the user's configuration file, found as the desktop finds it."*
##
## Four facts follow, and each case below asserts one at the runtime the
## binary starts with (`main.nim` calls `wireWordWrap(rt)` with no file):
##
##   1. **no file argument means the file the desktop finds** — the first
##      `.config.yaml` in the working directory or one of its parents, else
##      the one in the configuration directory (`ct_home.ctConfigDir`:
##      `$CODETRACER_HOME/config`); with neither, the default (off);
##   2. **a single bad value is said** as `<file>: <problem>`, and the default
##      runs for that entry while the good entries apply;
##   3. **a remembered document that does not decode is said** — refused by
##      name and left as it is (`viewmodel/host/word_wrap_preference`'s
##      header), with the configuration running instead;
##   4. **an ordinary start says nothing, so it does not blank the status
##      line**: `main.nim` puts its start-up note on the status line BEFORE it
##      calls `wireWordWrap`, and a start with nothing to report must leave
##      that note where it is.
##
## ## The expected values are the test's own
##
## Every expected mode and column is read off the configuration text THIS
## test wrote, and every path is one this test composed; nothing expected is
## computed by the host under test. The configuration directory is spelled
## from `ct_home`'s documented layout (`$CODETRACER_HOME/config/.config.yaml`)
## rather than asked of `ctConfigDir()`, and the remembered document's name
## (`word-wrap`) from `word_wrap_preference`'s header.
##
## ## Hermetic
##
## Each case gets its own `createTempDir()` world: `CODETRACER_HOME`, the
## native state root (`CODETRACER_TUI_LAYOUT_DIR`) and the WORKING DIRECTORY
## all point into it, and all three are put back afterwards — the working
## directory matters because the desktop's search starts there, and a
## `.config.yaml` in the checkout would otherwise be what case 1 finds. No
## file outside the world is read or written.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test`
## template injects into its own scope; inside a `proc` (or a closure handed
## to one) that symbol is invisible and a failed check still prints `[OK]`.
## The world is therefore a template, and the helpers return values.

import std/[os, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import codetracer_embed

import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../host/word_wrap_host
import ../../viewmodel/host/native_state
import ../../viewmodel/viewmodels/word_wrap_setting

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 32

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 120
  Rows = 40
  HomeEnvVar = "CODETRACER_HOME"
  StartupNote = "opening /work/demo …"
    ## A note already on the status line when `wireWordWrap` runs, shaped like
    ## the one `main.nim`'s replay loop writes before it.
  SomeFile = "/work/demo/src/long.py"
  OtherFile = "/work/demo/src/short.py"
    ## Absolute paths, as the runtime keys a file's wrap (`runtime.wrapKey`).
    ## A file nobody toggled follows the configuration.
  ColumnConfig = "editor:\n  wordWrap: wordWrapColumn\n  wordWrapColumn: 40\n"
  BoundedConfig = "editor:\n  wordWrap: bounded\n  wordWrapColumn: 60\n"
  PersistentConfig = "editor:\n  wordWrap: wordWrapColumn\n" &
                     "  wordWrapColumn: 40\n  wordWrapPersistence: persistent\n"

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc startedRuntime(): TuiRuntime =
  ## A runtime as `main.nim` has it when it calls `wireWordWrap`: built, with
  ## the start-up note already on the status line.
  result = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  result.app.notification = StartupNote

type
  World = object
    base: string
    home: string
      ## `$CODETRACER_HOME`.
    state: string
      ## The native state root.
    work: string
      ## The working directory's PARENT, so a file here is found by the walk.
    cwd: string
      ## The working directory: an empty folder.

proc newWorld(): World =
  let base = createTempDir("word-wrap-host-", "")
  result = World(base: base, home: base / "home", state: base / "state",
                 work: base / "work", cwd: base / "work" / "project")
  createDir(result.home)
  createDir(result.state)
  createDir(result.cwd)

template withWorld(w, body: untyped) =
  ## Run `body` with `CODETRACER_HOME`, the state root and the working
  ## directory inside a fresh world, and put all three back afterwards.
  let w = newWorld()
  let savedCwd = getCurrentDir()
  let hadHome = existsEnv(HomeEnvVar)
  let savedHome = getEnv(HomeEnvVar)
  let hadState = existsEnv(NativeStateDirEnvVar)
  let savedState = getEnv(NativeStateDirEnvVar)
  putEnv(HomeEnvVar, w.home)
  putEnv(NativeStateDirEnvVar, w.state)
  setCurrentDir(w.cwd)
  try:
    body
  finally:
    setCurrentDir(savedCwd)
    if hadHome: putEnv(HomeEnvVar, savedHome) else: delEnv(HomeEnvVar)
    if hadState: putEnv(NativeStateDirEnvVar, savedState)
    else: delEnv(NativeStateDirEnvVar)
    removeDir(w.base)

suite "the terminal's word wrap: its configuration and what it says":

  test "with no file argument, the configuration the desktop finds is the default":
    # THE DEFECT CLASS: a host that reads only a file it was HANDED, so the
    # shipped binary — which hands it none — runs the default whatever the
    # user configured. The three steps below grow the world one file at a
    # time and start a fresh runtime after each.
    withWorld(w):
      # Nothing anywhere: a fresh install runs the default, which is off.
      let fresh = startedRuntime()
      fresh.wireWordWrap()
      ck fresh.wordWrap.setting.mode == wwmOff
      ck not fresh.wordWrap.wrapsFor(SomeFile)

      # The configuration directory's file, `$CODETRACER_HOME/config`.
      createDir(w.home / "config")
      writeFile(w.home / "config" / ".config.yaml", ColumnConfig)
      let fromConfigDir = startedRuntime()
      fromConfigDir.wireWordWrap()
      ck fromConfigDir.wordWrap.setting.mode == wwmColumn
      ck fromConfigDir.wordWrap.setting.column == 40
      ck fromConfigDir.wordWrap.wrapsFor(SomeFile)

      # A file in a PARENT of the working directory is nearer, and it wins
      # over the configuration directory's — the desktop's search order.
      writeFile(w.work / ".config.yaml", BoundedConfig)
      let fromWalk = startedRuntime()
      fromWalk.wireWordWrap()
      ck fromWalk.wordWrap.setting.mode == wwmBounded
      ck fromWalk.wordWrap.setting.column == 60
      ck fromWalk.wordWrap.wrapsFor(SomeFile)

      # None of the three had anything to report, so the start-up note
      # survived each of them.
      ck fresh.app.notification == StartupNote
      ck fromConfigDir.app.notification == StartupNote
      ck fromWalk.app.notification == StartupNote

  test "a single bad value in the editor block is said as `<file>: <problem>`":
    # THE DEFECT CLASS: a problem reported only past some count, so the
    # commonest mistake — ONE misspelt value — runs the default in silence.
    withWorld(w):
      let file = w.base / "one-bad-value.yaml"
      writeFile(file, "editor:\n  wordWrap: sideways\n  wordWrapColumn: 40\n")
      let rt = startedRuntime()
      rt.wireWordWrap(file)
      checkpoint("notification: " & rt.app.notification)
      # `<file>: <problem>`, the problem naming the entry and the value.
      ck rt.app.notification.startsWith(file & ": ")
      ck rt.app.notification.contains("editor.wordWrap")
      ck rt.app.notification.contains("'sideways'")
      # The default runs for the bad entry; the good entry still applies.
      ck rt.wordWrap.setting.mode == wwmOff
      ck rt.wordWrap.setting.column == 40

      # THE TWIN, through the same call: the same file with the value put
      # right says nothing, and the note on the status line stays.
      writeFile(file, ColumnConfig)
      let good = startedRuntime()
      good.wireWordWrap(file)
      ck good.app.notification == StartupNote
      ck good.wordWrap.setting.mode == wwmColumn

  test "a remembered document that does not decode is said, and an ordinary start keeps the note":
    withWorld(w):
      let config = w.base / "persistent.yaml"
      writeFile(config, PersistentConfig)
      let remembered = w.state / "word-wrap"

      # AN ORDINARY PERSISTENT START, nothing remembered yet: nothing to say,
      # so the start-up note is still what the status line shows. A host that
      # assigned the (empty) load message unconditionally would blank it.
      let ordinary = startedRuntime()
      ordinary.wireWordWrap(config)
      ck ordinary.wordWrap.setting.persistence == wwpPersistent
      ck ordinary.wordWrap.modeFor(SomeFile) == wwmColumn
      ck ordinary.app.notification == StartupNote

      # A DOCUMENT THAT DECODES: its toggle is laid over the configuration,
      # and there is still nothing to say.
      writeFile(remembered, "off\t" & SomeFile & "\n")
      let restored = startedRuntime()
      restored.wireWordWrap(config)
      ck restored.wordWrap.modeFor(SomeFile) == wwmOff
      ck restored.wordWrap.modeFor(OtherFile) == wwmColumn
      ck restored.app.notification == StartupNote

      # A DOCUMENT THAT DOES NOT DECODE — a line with no `<TAB><path>`: it is
      # refused BY NAME on the status line, the configuration runs instead,
      # and the file is left exactly as it was.
      let garbage = "sideways\n"
      writeFile(remembered, garbage)
      let refused = startedRuntime()
      refused.wireWordWrap(config)
      checkpoint("notification: " & refused.app.notification)
      ck refused.app.notification != StartupNote
      ck refused.app.notification.contains(remembered)
      ck refused.app.notification.contains("'sideways'")
      ck refused.wordWrap.modeFor(SomeFile) == wwmColumn
      ck readFile(remembered) == garbage

      # …and the same document under an EPHEMERAL configuration is not read
      # at all, so there is nothing to refuse and the note stays.
      let ephemeralConfig = w.base / "ephemeral.yaml"
      writeFile(ephemeralConfig, ColumnConfig)
      let ephemeral = startedRuntime()
      ephemeral.wireWordWrap(ephemeralConfig)
      ck ephemeral.wordWrap.setting.persistence == wwpEphemeral
      ck ephemeral.app.notification == StartupNote
      ck readFile(remembered) == garbage

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
