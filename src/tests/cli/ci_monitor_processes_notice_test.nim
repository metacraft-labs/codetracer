## ci_monitor_processes_notice_test.nim
##
## `ct ci start`, `ct ci exec` and `ct ci run` say what `--monitor-processes`
## uploads: in their help, and once on standard error when it is on, by the
## option or by its environment variable, before the first request and before the
## command starts.
##
## The real `ct` runs. A loopback server answers it, and scripts that refuse
## stand in for `bpftrace` and `sudo`. What is said doesn't depend on whether
## monitoring can start on this host.
##
## Compile and run:
##   nim c -r -d:ssl --threads:on src/tests/cli/ci_monitor_processes_notice_test.nim

import std/[asyncdispatch, asynchttpserver, atomics, os, osproc, strutils, unittest]

const
  Notice = "Uploads the process tree of the command to the CI server, " &
    "including each process's environment variables with their values."
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  Root = currentSourcePath().parentDir.parentDir.parentDir.parentDir
  Unreachable = "http://127.0.0.1:1"
    ## Nothing answers there.

proc ctBinary(): string =
  ## The binary the other suites of this lane use.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR", Root / "src" / "build-debug-repro") /
      "bin" / "ct"

var
  serverPort: Atomic[int]
  stopServer: Atomic[bool]
  requests: Atomic[int]
  serverThread: Thread[void]

proc serve() {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc answer(req: Request) {.async, gcsafe.} =
      requests.atomicInc
      await req.respond(Http200,
        "{\"id\": \"" & RunId & "\", \"status\": \"Running\"}",
        newHttpHeaders({"Content-Type": "application/json"}))
    server.listen(Port(0), "127.0.0.1")
    serverPort.store(int(server.getPort()))
    var next = server.acceptRequest(answer)
    while not stopServer.load():
      poll(20)
      if next.finished:
        next = server.acceptRequest(answer)
    server.close()

proc script(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc variableOf(ct: string): string =
  ## `ct`'s loader reads an option from `<its own path>_<NAME>`, upper-cased
  ## (`codetracerconf.ctEnvKey`).
  (expandFilename(ct) & "_MONITOR_PROCESSES").toUpperAscii.multiReplace(
    ("-", "_"), (" ", "_"))

type Said = object
  output, errors: string
  exitCode: int

var cases = 0
let scratch = getTempDir() / ("ct-ci-monitor-notice-" & $getCurrentProcessId())

proc ci(command: string; options: seq[string] = @[]; variable = "";
        server = ""): Said =
  ## `ct ci <command>` in a folder of its own, with a CI run for `exec`.
  inc cases
  let dir = scratch / $cases
  createDir(dir / "bin")
  createDir(dir / "ci")
  createDir(dir / "home")
  let errors = dir / "errors"
  # The command says whether the notice was there when it started.
  script(dir / "program", "echo 'the command ran'\n" &
    "while IFS= read -r line; do\n" &
    "  case \"$line\" in 'Uploads the process tree'*) echo 'after the notice' ;; esac\n" &
    "done < " & quoteShell(errors) & "\n")
  script(dir / "bin" / "bpftrace", "exit 1\n")
  script(dir / "bin" / "sudo", "exit 1\n")
  let url = if server.len > 0: server
            else: "http://127.0.0.1:" & $serverPort.load()
  if command == "exec":
    writeFile(dir / "ci" / "ci-run.json",
      "{\"runId\": \"" & RunId & "\", \"tenantId\": \"t\", \"baseUrl\": \"" & url &
      "\", \"token\": \"\", \"sequenceCounter\": 0}")
  var cmd = "cd " & quoteShell(dir) & " && timeout 60 env" &
    " PATH=" & quoteShell(dir / "bin" & ":" & getEnv("PATH")) &
    " XDG_CONFIG_HOME=" & quoteShell(dir / "home") &
    " CODETRACER_HOME=" & quoteShell(dir / "home") &
    " CODETRACER_STATE_DIR=" & quoteShell(dir / "ci")
  if variable.len > 0:
    cmd.add " " & quoteShell(variableOf(ctBinary()) & "=" & variable)
  cmd.add " " & quoteShell(ctBinary())
  var args = @["ci", command, "--token", "not-a-real-token", "--org", "t",
               "--base-url", url] & options
  if command != "start":
    args.add dir / "program"
  for arg in args:
    cmd.add " " & quoteShell(arg)
  let (output, exitCode) = execCmdEx(cmd & " 2>" & quoteShell(errors) & " </dev/null")
  result = Said(output: output, errors: readFile(errors), exitCode: exitCode)
  checkpoint("ct ci " & command & " " & options.join(" ") &
    (if variable.len > 0: " (variable: " & variable & ")" else: "") & ": exit " &
    $exitCode & "\n" & output & "\n-- standard error:\n" & result.errors)

suite "ct ci says what --monitor-processes uploads":
  createDir(scratch)
  serverThread.createThread(serve)
  while serverPort.load() == 0:
    sleep(5)

  for command in ["start", "exec", "run"]:
    test "ct ci " & command & " --help says it":
      let help = execCmdEx(quoteShell(ctBinary()) & " ci " & command & " --help")
      checkpoint(help.output)
      check help.exitCode == 0
      # The page is wrapped to its width.
      check Notice in help.output.splitWhitespace().join(" ")

    test "ct ci " & command & " says it once when it is on, and not when it is off":
      for (options, variable, expected) in [
          (@["--monitor-processes"], "", 1), (@[], "true", 1),
          (@[], "", 0), (@[], "false", 0), (@["--monitor-processes=false"], "true", 0)]:
        let before = requests.load()
        let said = ci(command, options, variable)
        check said.errors.count(Notice) == expected
        check Notice notin said.output
        # The control: on or off, the command did its work.
        check said.exitCode == 0
        check requests.load() > before
        if command != "start":
          check "the command ran" in said.output
          check ("after the notice" in said.output) == (expected == 1)

  for command in ["start", "run"]:
    test "ct ci " & command & " says it before the first request":
      # Nothing answers, so the command ends at its first request.
      let on = ci(command, @["--monitor-processes"], server = Unreachable)
      check on.exitCode != 0
      check on.errors.count(Notice) == 1
      check "the command ran" notin on.output
      let off = ci(command, server = Unreachable)
      check off.exitCode != 0
      check Notice notin off.errors

  test "the generated reference has the same text for the three commands":
    let reference = readFile(Root / "docs/book-isonim/content/reference/ct_cli.cli.json")
    check reference.count("\"help\": \"" & Notice & "\"") == 3

  stopServer.store(true)
  joinThread(serverThread)
  removeDir(scratch)
