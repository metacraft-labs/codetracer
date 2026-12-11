## ct_home_node_roots_test.nim — `common/ct_home` on node, the build the
## Electron main process resolves every per-user location with: no root
## depends on the directory the process runs in.
##
## 1. A relative `CODETRACER_HOME` is taken relative to `os.homedir()`, never
##    the current directory, whichever directory the process is in.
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

const Touched = ["CODETRACER_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"]

proc main() =
  echo "[Suite] ct_home on node: every root is absolute"
  var saved: seq[(string, JsObject)]
  for name in Touched:
    saved.add((name, envOrUndefined(cstring name)))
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
      if value.isUndefined: unsetEnv(cstring name)
      else: setEnv(cstring name, value.to(cstring))
    removeTree(dirA)
    removeTree(dirB)
  echo "CHECKS: ", checks
  if failedChecks > 0:
    exitProcess(1)

main()
