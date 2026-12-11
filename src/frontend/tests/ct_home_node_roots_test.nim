## ct_home_node_roots_test.nim — `common/ct_home` on node, the build the
## Electron main process resolves every per-user location with: no root
## depends on the directory the process runs in.
##
## 1. A relative `CODETRACER_HOME` is taken relative to the home directory
##    `HOME` names, never the current directory, whichever directory the
##    process is in; with `HOME` unset or relative it counts as unset (node's
##    `os.homedir()` would still answer, from the password database), as in
##    `libs/ct-home`.
## 2. A relative `XDG_CONFIG_HOME` / `XDG_STATE_HOME` is ignored and the
##    home-relative default used (XDG Base Directory Specification).
## 3. Controls: absolute values are used as given.
##
## The C build's twin is `src/common/ct_home_relative_values_test.nim`.
## Nothing is written: the cases only compute paths.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[jsffi, os]

import ../../common/ct_home

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc tempDir(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-home-node-'))".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc homeDir(): cstring {.importjs: "require('os').homedir()".}
proc joinNode(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}
proc cwd(): cstring {.importjs: "process.cwd()".}
proc chdir(path: cstring) {.importjs: "process.chdir(#)".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc unsetEnv(name: cstring) {.importjs: "delete process.env[#]".}
proc envOrUndefined(name: cstring): JsObject {.importjs: "process.env[#]".}
proc platform(): cstring {.importjs: "(process.platform)".}
proc failHomedir() {.importjs: "(globalThis.ctSavedHomedir = require('os').homedir, require('os').homedir = function () { throw new Error('os.homedir() was consulted'); })".}
  ## Make node's `os.homedir()` throw, as it does with no `HOME` and no
  ## password-database entry: a resolver that does not need it must not call it.
proc restoreHomedir() {.importjs: "(require('os').homedir = globalThis.ctSavedHomedir)".}

proc restoreEnv(name: string; value: JsObject) =
  if value.isUndefined: unsetEnv(cstring name)
  else: setEnv(cstring name, value.to(cstring))

let homeVar = if $platform() == "win32": "USERPROFILE" else: "HOME"
let touched = @["CODETRACER_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", homeVar]

proc main() =
  echo "[Suite] ct_home on node: every root is absolute"
  var saved: seq[(string, JsObject)]
  for name in touched:
    saved.add((name, envOrUndefined(cstring name)))
  let savedHome = envOrUndefined(cstring homeVar)
  let original = cwd()
  let dirA = tempDir()
  let dirB = tempDir()
  let home = $homeDir()
  try:
    for dir in [dirA, dirB]:
      chdir(dir)
      let where = " (from " & $dir & ")"

      setEnv("CODETRACER_HOME", "rel-profile")
      unsetEnv("XDG_CONFIG_HOME")
      unsetEnv("XDG_STATE_HOME")
      let expected = $joinNode(cstring home, "rel-profile")
      ck codetracerHome() == expected,
         "a relative CODETRACER_HOME is taken from the home directory" & where
      ck ctStateDir() == expected / "state",
         "  and its areas follow it" & where
      ck codetracerHome() != $joinNode(dir, "rel-profile"),
         "  never the current directory" & where

      let absolute = $joinNode(dir, "absolute-profile")
      setEnv("CODETRACER_HOME", cstring absolute)
      ck codetracerHome() == absolute,
         "an absolute CODETRACER_HOME is used as given" & where

      unsetEnv(cstring homeVar)
      ck codetracerHome() == absolute,
         "  and needs no home directory" & where
      setEnv("CODETRACER_HOME", "rel-profile")
      ck codetracerHome() == "",
         "with " & homeVar & " unset, a relative CODETRACER_HOME counts as unset" & where
      setEnv(cstring homeVar, "relative-home")
      ck codetracerHome() == "",
         "with a relative " & homeVar & ", a relative CODETRACER_HOME counts as unset" & where
      restoreEnv(homeVar, savedHome)

      failHomedir()
      try:
        setEnv("CODETRACER_HOME", cstring absolute)
        ck codetracerHome() == absolute,
           "an absolute CODETRACER_HOME never consults os.homedir()" & where
        setEnv("CODETRACER_HOME", "rel-profile")
        ck codetracerHome() == expected,
           "a relative one is taken from HOME itself, not os.homedir()" & where
      finally:
        restoreHomedir()

      unsetEnv("CODETRACER_HOME")
      setEnv("XDG_CONFIG_HOME", "rel/cfg")
      setEnv("XDG_STATE_HOME", "rel/state")
      ck ctConfigDir() == home / ".config" / "codetracer",
         "a relative XDG_CONFIG_HOME is ignored" & where
      ck ctStateDir() == home / ".local" / "state" / "codetracer",
         "a relative XDG_STATE_HOME is ignored" & where

      setEnv("XDG_CONFIG_HOME", cstring($dir & "/cfg"))
      ck ctConfigDir() == $dir & "/cfg" / "codetracer",
         "an absolute XDG_CONFIG_HOME is honoured" & where
  finally:
    chdir(original)
    for (name, value) in saved:
      restoreEnv(name, value)
    removeTree(dirA)
    removeTree(dirB)
  echo "CHECKS: ", checks
  if failedChecks > 0:
    exitProcess(1)

main()
