## stand_in_ct_prefix.nim
##
## A scratch `CODETRACER_PREFIX` whose `bin/ct` is a stand-in script, for the
## main-process suites that must see exactly how `ct` is started without
## running it.
##
## `common/paths` resolves `codetracerExe` ONCE, at module load, from
## `CODETRACER_PREFIX` (`<prefix>/bin/ct` when it exists). So this module sets
## the variable at ITS load, and a suite imports it before anything that
## imports `common/paths`: Nim emits an imported module's top-level code in
## import order. Importing it later leaves `codetracerExe` pointing wherever
## the environment pointed it — possibly a real `ct` — which
## `standInCtPath` lets the suite check that before it starts anything.
##
## The stand-in writes its arguments, one per line, to `<prefix>/argv.txt`,
## prints `error: stand-in ct refused the download` and exits 1, so no
## download and no trace load follow.

import std/jsffi

const StandInCtScript = """#!/bin/sh
printf '%s\n' "$@" > "$(dirname "$0")/../argv.txt"
echo "error: stand-in ct refused the download"
exit 1
"""

proc setUpStandInCt(script: cstring): cstring {.importjs: """(function (script) {
  var os = require('os'), path = require('path'), fs = require('fs');
  var dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ct-stand-in-'));
  fs.mkdirSync(path.join(dir, 'bin'));
  fs.writeFileSync(path.join(dir, 'bin', 'ct'), script, {mode: 0o755});
  process.env.CODETRACER_PREFIX = dir;
  return dir;
})(#)""".}

let standInCtDir* = setUpStandInCt(cstring(StandInCtScript))
  ## The scratch prefix; the suite removes it when it ends.

proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}

proc standInCtArgvFile*(): cstring =
  joinPath(standInCtDir, cstring"argv.txt")

proc standInCtPath*(): cstring =
  joinPath(joinPath(standInCtDir, cstring"bin"), cstring"ct")
