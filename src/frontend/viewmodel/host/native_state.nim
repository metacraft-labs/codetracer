## native_state.nim — where a NATIVE host (the terminal, GPUI) keeps the state
## it writes for itself, and how it writes a small document there: through
## `common/config_file_write` (re-exported), the one writer of files a user
## may manage, so a state root kept in dotfiles (Stow) stays linked.
##
## `$CODETRACER_TUI_LAYOUT_DIR` if set, else `$CODETRACER_HOME/state`, else
## `$XDG_STATE_HOME/codetracer`, else `~/.local/state/codetracer`. The middle
## step is `common/ct_home.ctStateDir`'s rule, spelt here (this module imports
## no more of `common/` than the dependency-free writer), with its two
## absolute-root rules: a relative `CODETRACER_HOME` is taken from the home
## directory `HOME` names, never the current one (and counts as unset when
## that is not absolute), and a relative `XDG_STATE_HOME` is ignored (XDG
## Base Directory Specification);
## `src/common/ct_home_isolation_test.nim` pins that the two agree. The override keeps PLAT-6's name because it is
## the hook every Tier-2 suite already uses to point a spawned binary at a
## directory of its own; it overrides the whole root, not only the layout.
##
## `tui/host/layout_store.layoutStateRoot` is this function — one root, so a
## preference and a layout written by the same user land beside each other.
##
## Native-only: it asks the environment and the filesystem.

import std/[os, strutils]

import ../../../common/config_file_write

export config_file_write

const
  NativeStateDirEnvVar* = "CODETRACER_TUI_LAYOUT_DIR"
    ## Overrides the whole state root.
  NativeStateHomeEnvVar* = "XDG_STATE_HOME"
  NativeCodetracerHomeEnvVar* = "CODETRACER_HOME"
    ## Relocates every per-user location (`common/ct_home`); below the
    ## layout override, above XDG.
  StagedWriteSuffix* = ".new"
    ## The suffix the old staged write used. Nothing is staged under it any
    ## more; suites assert that no such file is left behind.

proc nativeStateRoot*(): string =
  let override = getEnv(NativeStateDirEnvVar)
  if override.len > 0:
    return override
  let ctHome = getEnv(NativeCodetracerHomeEnvVar).strip()
  if ctHome.len > 0:
    if ctHome.isAbsolute:
      return ctHome / "state"
    # Taken from `HOME` (`USERPROFILE` on Windows) itself, as `ct_home` does;
    # with no absolute home directory to take it from, it counts as unset.
    let home = getEnv(when defined(windows): "USERPROFILE" else: "HOME")
    if home.len > 0 and home.isAbsolute:
      return home / ctHome / "state"
  let stateHome = getEnv(NativeStateHomeEnvVar)
  if stateHome.len > 0 and stateHome.isAbsolute:
    return stateHome / "codetracer"
  getHomeDir() / ".local" / "state" / "codetracer"

proc writeStaged*(path, text: string): string =
  ## Write a state document: `config_file_write.writeConfigFile`, in place
  ## and journaled, so a document the user keeps linked from dotfiles stays
  ## linked (this used to rename a `.new` file over `path`, which replaced a
  ## symlink with a private copy and split a hardlink). Returns "" on
  ## success, else a one-line message naming the path.
  writeConfigFile(path, text).failureText

const TerminalViewsFileName* = "terminal-views.json"
  ## PLAT-52: which view (lines / screen) the user chose for each recording's
  ## Terminal Output pane (Terminal-Output-Pane.md §3: "remembers the user's
  ## choice per recording"), beside the layout and keymap preferences.

proc terminalViewsPath*(): string =
  nativeStateRoot() / TerminalViewsFileName

proc readTerminalViews*(): string =
  ## The remembered choices' JSON, "" when there are none or the file cannot
  ## be read (a fresh choice then starts the file again).
  let path = terminalViewsPath()
  try:
    if fileExists(path): readFile(path) else: ""
  except CatchableError:
    ""
