## ct_argv_stub.nim
##
## A STAND-IN `ct` FOR SUITES THAT DRIVE THE MAIN PROCESS'S RECORDING
## HANDLERS, so that they can read the exact command line the desktop runs.
##
## `index/traces.nim` starts every recording as `<codetracerExe> record ...`,
## and `codetracerExe` is fixed when `common/paths.nim` loads: it is
## `$CODETRACER_PREFIX/bin/ct` when that file exists, else the bare `ct` on
## PATH. At load, this module creates a scratch prefix whose `bin/ct` appends
## its arguments, as one JSON array per line, to `ct-invocations.jsonl` beside
## `bin/`, prints nothing and exits 0, and then points `CODETRACER_PREFIX` at
## that prefix. Nothing else is replaced: the handlers, `fs`, `child_process`
## and the spawned process are the real ones. The stand-in runs under the same
## node binary as the suite (`process.execPath`), so it needs nothing on PATH.
##
## Import it FIRST, before any module that imports `common/paths`. Nim emits an
## imported module's top-level code in import order, so the variable is set by
## the time `paths.nim` reads it.

import std/jsffi

{.emit: """
(function () {
  var fs = require('fs'), os = require('os'), path = require('path');
  var prefix = fs.mkdtempSync(path.join(os.tmpdir(), 'ct-argv-stub-'));
  fs.mkdirSync(path.join(prefix, 'bin'));
  var stub = path.join(prefix, 'bin', 'ct');
  fs.writeFileSync(stub,
    '#!' + process.execPath + '\n' +
    "require('fs').appendFileSync(require('path').join(__dirname, '..', " +
    "'ct-invocations.jsonl'), JSON.stringify(process.argv.slice(2)) + '\\n');\n");
  fs.chmodSync(stub, 0o755);
  process.env.CODETRACER_PREFIX = prefix;
  globalThis.__ctArgvStubPrefix = prefix;
})();
""".}

proc ctStubPrefix*(): cstring {.importjs: "(globalThis.__ctArgvStubPrefix)".}
  ## The scratch prefix; its `bin/ct` is the stand-in.

proc ctInvocationsJs(): JsObject {.importjs: """(function () {
  var fs = require('fs'), path = require('path');
  var log = path.join(globalThis.__ctArgvStubPrefix, 'ct-invocations.jsonl');
  if (!fs.existsSync(log)) { return []; }
  return fs.readFileSync(log, 'utf8').split('\n')
    .filter(function (line) { return line.length > 0; })
    .map(function (line) { return JSON.parse(line); });
})()""".}

proc ctInvocations*(): seq[seq[cstring]] =
  ## Every command line the stand-in was run with so far, oldest first,
  ## without the program name (`record`, `build`, `trace-metadata`, ...).
  cast[seq[seq[cstring]]](ctInvocationsJs())

proc removeCtStubPrefix*() {.importjs:
  "require('fs').rmSync(globalThis.__ctArgvStubPrefix, {recursive: true, force: true})".}
  ## Delete the scratch prefix and the log in it.
