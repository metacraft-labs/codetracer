## ct_host_trace_import.nim — run the real `ct host --trace-path <path>` until
## it has imported the recording, and say where the recording store put it.
##
## Not a suite: the lane runs `test_*.nim` only. The host that follows the
## import is not what these suites look at, so it is stopped as soon as the
## recording's id is printed.

import std/[os, osproc, strtabs, strutils, times]
import ct_host_harness
export ctBinary

const ImportTimeoutMs = 120_000

type
  HostedImport* = object
    id*: string       ## The recording id `ct host` printed, "" without one.
    folder*: string   ## The recording's folder in the store.
    output*: string   ## What `ct host` printed.

proc importedId(output: string): string =
  ## The recording id `ct host` prints once the import is done, "" before.
  const marker = "imported as trace id "
  let at = output.find(marker)
  if at < 0: return ""
  output[at + marker.len .. ^1].splitLines()[0].strip()

proc hostImport*(tracePath, scratch: string): HostedImport =
  ## Import `tracePath` with a `CODETRACER_HOME` and a `TMPDIR` of its own
  ## under `scratch`, which the caller removes.
  createDir(scratch / "tmp")
  var env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["CODETRACER_HOME"] = scratch / "ct-home"
  env["TMPDIR"] = scratch / "tmp"
  env["CODETRACER_IN_UI_TEST"] = "1"
  let logPath = scratch / "ct-host.log"
  env["CT_TEST_LOG"] = logPath
  let shell = findExe("sh")
  doAssert shell.len > 0, "no `sh` on PATH to start `ct host` through"
  let p = startProcess(shell, workingDir = root, env = env,
    args = @["-c", "exec >\"$CT_TEST_LOG\" 2>&1; exec \"$@\"", "sh",
             ctBinary, "host", "--trace-path", tracePath, "0", "--port=0",
             "--idle-timeout=1ms", "--backend-socket-port=0",
             "--frontend-socket=0"],
    options = {})
  let started = epochTime()
  while true:
    result.output = readLog(logPath)
    if result.output.importedId.len > 0 or p.peekExitCode() != -1 or
       (epochTime() - started) * 1000 > ImportTimeoutMs:
      break
    sleep(200)
  if p.peekExitCode() == -1:
    p.terminate()
    discard p.waitForExit()
  p.close()
  result.id = result.output.importedId
  result.folder = scratch / "ct-home" / "data" / result.id
