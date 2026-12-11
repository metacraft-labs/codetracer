## ct_home_relative_values_test — no per-user root depends on the directory a
## command runs in.
##
##   * A relative `CODETRACER_HOME` is taken relative to the user's home
##     directory, never the current one, by `ct_home` and by the local
##     spellings that must agree with it (`native_state.nativeStateRoot`,
##     `ci_state.stateDir`).
##   * A relative `XDG_*_HOME` is ignored and the home-relative default is
##     used, as the XDG Base Directory Specification requires
##     (https://specifications.freedesktop.org/basedir-spec/latest/).
##
## Each case runs from two different scratch directories and expects the same
## answer from both. Nothing is written under the resolved roots: the cases
## only compute paths.

import std/[os, strutils, unittest]

import ct_home
import ../ct/ci/ci_state
import ../frontend/viewmodel/host/native_state

template withEnv(pairs: openArray[(string, string)]; body: untyped) =
  ## Set (or, for "", DELETE) each variable for `body`, then restore it.
  block:
    var saved: seq[(string, bool, string)] = @[]
    for (k, v) in pairs:
      saved.add((k, existsEnv(k), getEnv(k)))
      if v.len == 0: delEnv(k) else: putEnv(k, v)
    try:
      body
    finally:
      for (k, had, old) in saved:
        if had: putEnv(k, old) else: delEnv(k)

let cwdA = getTempDir() / ("ct-home-relative-a-" & $getCurrentProcessId())
let cwdB = getTempDir() / ("ct-home-relative-b-" & $getCurrentProcessId())

template fromBothDirectories(body: untyped) =
  ## Run `body` with each scratch directory as the current one.
  let original = getCurrentDir()
  for dir in [cwdA, cwdB]:
    createDir(dir)
    setCurrentDir(dir)
    try:
      checkpoint("current directory: " & dir)
      body
    finally:
      setCurrentDir(original)
      removeDir(dir)

proc outside(path, dir: string): bool =
  ## `path` is not `dir` and does not lie inside it.
  let p = path.replace('\\', '/')
  let d = dir.replace('\\', '/').strip(leading = false, chars = {'/'})
  p != d and not p.startsWith(d & "/")

# The variables that pick a more specific location than the ones under test.
const NoSpecificOverride = [("CODETRACER_TUI_LAYOUT_DIR", ""),
                            ("CODETRACER_STATE_DIR", "")]

suite "a relative CODETRACER_HOME":

  test "is taken from the home directory, never the current one":
    withEnv(NoSpecificOverride):
      withEnv([("CODETRACER_HOME", "rel-profile")]):
        let expected = getHomeDir() / "rel-profile"
        fromBothDirectories:
          check codetracerHome() == expected
          check ctStateDir() == expected / "state"
          check ctConfigDir() == expected / "config"
          check ctDataDir() == expected / "data"
          check ctCacheDir() == expected / "cache"
          check nativeStateRoot() == expected / "state"
          check ci_state.stateDir() == expected / "state" / "ci"
          check codetracerHome().outside(getCurrentDir())
          check nativeStateRoot().outside(getCurrentDir())

  test "an absolute one is used as given":
    let absolute = getTempDir() / "ct-home-absolute-profile"
    withEnv(NoSpecificOverride):
      withEnv([("CODETRACER_HOME", absolute)]):
        fromBothDirectories:
          check codetracerHome() == absolute
          check ctStateDir() == absolute / "state"
          check nativeStateRoot() == absolute / "state"

suite "a relative XDG base directory":

  test "is ignored, and the home-relative default used":
    let home = getHomeDir()
    withEnv(NoSpecificOverride):
      withEnv([("CODETRACER_HOME", ""),
               ("XDG_STATE_HOME", "rel/state"), ("XDG_CONFIG_HOME", "rel/cfg"),
               ("XDG_DATA_HOME", "rel/data"), ("XDG_CACHE_HOME", "rel/cache")]):
        fromBothDirectories:
          check ctStateDir() == home / ".local" / "state" / "codetracer"
          check ctConfigDir() == home / ".config" / "codetracer"
          check ctDataDir() == home / ".local" / "share" / "codetracer"
          check ctCacheDir() == home / ".cache" / "codetracer"
          check nativeStateRoot() == home / ".local" / "state" / "codetracer"

  test "an absolute one is honoured":
    let base = getTempDir() / "ct-home-xdg-absolute"
    withEnv(NoSpecificOverride):
      withEnv([("CODETRACER_HOME", ""),
               ("XDG_STATE_HOME", base / "state"), ("XDG_CONFIG_HOME", base / "cfg"),
               ("XDG_DATA_HOME", base / "data"), ("XDG_CACHE_HOME", base / "cache")]):
        fromBothDirectories:
          check ctStateDir() == base / "state" / "codetracer"
          check ctConfigDir() == base / "cfg" / "codetracer"
          check ctDataDir() == base / "data" / "codetracer"
          check ctCacheDir() == base / "cache" / "codetracer"
          check nativeStateRoot() == base / "state" / "codetracer"
