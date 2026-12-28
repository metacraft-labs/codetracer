## Children keep the caller's library path when none is configured.
##
## LANE: `main-process`. `lib/electron_lib` gives every program it starts the
## `LD_LIBRARY_PATH` named by `CT_LD_LIBRARY_PATH`. The
## release packages do not set that name, and an environment entry assigned an
## absent value holds the text "undefined" in Node. Each arm starts a real
## child through `readProcessOutcome` and reads what the child was given.

import std/[asyncjs, jsffi]

import ../lib/electron_lib

const
  Configured = cstring"CT_LD_LIBRARY_PATH"
  Given = cstring"LD_LIBRARY_PATH"
  Absent = "<absent>"
  PrintGiven = cstring"process.stdout.write(process.env.LD_LIBRARY_PATH ?? '<absent>')"

var nodePath {.importjs: "process.execPath", nodecl.}: cstring
proc unsetEnv(name: cstring) {.importjs: "delete process.env[#]".}
proc exitProcess(code: int) {.importjs: "process.exit(#)".}

var failed = 0

proc ck(got, wanted, name: string) =
  if got == wanted: echo "  [OK] ", name
  else:
    inc failed
    echo "  [FAILED] ", name, ": got \"", got, "\", wanted \"", wanted, "\""

proc given(): Future[string] {.async.} =
  ## The `LD_LIBRARY_PATH` a child sees.
  let outcome = await readProcessOutcome(nodePath, @[cstring"-e", PrintGiven])
  doAssert outcome.exitCode == 0, $outcome.stderr & $outcome.spawnError
  return $outcome.stdout

proc main() {.async.} =
  unsetEnv(Configured)
  unsetEnv(Given)
  let nothingSet = await given()
  nodeProcess.env[Given] = cstring"/callers/own"
  let nameUnset = await given()
  nodeProcess.env[Configured] = cstring""
  let nameEmpty = await given()
  nodeProcess.env[Configured] = cstring"/configured/lib"
  let nameSet = await given()

  ck(nothingSet, Absent, "nothing set: the child has none")
  ck(nameUnset, "/callers/own", "the name unset: the caller's stays")
  ck(nameEmpty, "/callers/own", "the name empty: the caller's stays")
  ck(nameSet, "/configured/lib", "the name set: the child gets it")
  exitProcess(if failed == 0: 0 else: 1)

discard main().catch(proc(error: Error) =
  echo "  [FAILED] ", error.message
  exitProcess(1))
