## record_exit_code_test.nim
##
## `ct record` and `ct ci exec --record` exit with the exit code of the program
## they recorded, once the recording is stored. A recording that failed has a
## message, no `recordingId:` line and a non-zero exit code.
##
## The real `ct` and the real `db-backend-record` run, on both routes a native
## program takes, and for what is stored also a `.nims` script, a shell and a Ruby
## script and `--server`:
##
## * a `.nim` program: `db-backend-record` compiles it and runs `ct-mcr`;
## * an executable: `db-backend-record` runs `ct-native-replay record`.
##
## `/bin/sh` scripts stand in for the Nim compiler, `ct-mcr`,
## `ct-native-replay` and the other recorders, because the real recorders need a CPU and a kernel that
## not every host of this lane has. Each writes a container made by the real
## trace writer and says what the program exited with the way its original does:
## `ct-mcr` by its exit code, `ct-native-replay` by the file
## `program-exit-code`. A loopback server answers `ct ci exec`. The help text of
## `--record` is read from the same `ct`.
##
## Compile and run:
##   nim c -r -d:ssl -d:useOpenssl3 --threads:on src/tests/cli/record_exit_code_test.nim

import std/[asyncdispatch, asynchttpserver, atomics, json, os, osproc,
            strutils, unittest]
import results
from codetracer_trace_writer/multi_stream_writer import
  initMultiStreamWriter, registerPath, registerStep, close, closeCtfs
import ../../ct/trace/recorder_output

const
  RunLimitSeconds = 60
    ## A case takes about a second; this ends one that hangs.
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  Refusal = "stand-in recorder: refusing to record"
  RecognizedAsC = """{
  "schema": "codetracer.target-recognition.v1",
  "target": "TARGET",
  "kind": "executable",
  "primary": {"language": "c", "confidence": "likely", "weight": 1,
              "evidence": ["dwarf:sources=1"]},
  "components": [{"language": "c", "confidence": "likely", "weight": 1,
                  "evidence": ["dwarf:sources=1"]}],
  "interpreter": null,
  "format": {"container": "elf", "arch": "x86_64", "os": null,
             "pie": true, "stripped": false},
  "debug_info": {"present": true, "kind": "dwarf"},
  "recommended": {"recorder": "ct-mcr", "backend": "mcr",
                  "strategy": "native"},
  "diagnostics": []
}
"""

proc repoRoot(): string =
  ## ``<repo>/src/tests/cli`` -> ``<repo>``
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  ## The binary the other suites of this lane use.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR",
                    repoRoot() / "src" / "build-debug-repro") / "bin" / "ct"

var
  serverPort: Atomic[int]
  stopServer: Atomic[bool]
  serverThread: Thread[void]
  registered: Channel[string]  ## what was sent to register a recording

proc serve() {.thread.} =
  ## What `ct ci exec` asks for: the run's status, its log lines, and with
  ## `--record` the registration of the recording. That answer names no address
  ## to upload to.
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc answer(req: Request) {.async, gcsafe.} =
      let headers = newHttpHeaders({"Content-Type": "application/json"})
      if req.url.path.endsWith("/traces"):
        registered.send(req.body)
      await req.respond(Http200,
        "{\"id\": \"" & RunId & "\", \"status\": \"Running\"}", headers)
    server.listen(Port(0), "127.0.0.1")
    serverPort.store(int(server.getPort()))
    var next = server.acceptRequest(answer)
    while not stopServer.load():
      poll(20)
      if next.finished:
        next = server.acceptRequest(answer)
    server.close()

type Box = object
  dir, bin, home, container: string
  noSteps: string  ## a container that was begun and holds no step

proc script(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc newBox(root, name: string): Box =
  ## A folder for one case: its own recordings, configuration and CI run, and
  ## the stand-ins. They read what to do from `code` and `writes`.
  result = Box(dir: root / name, bin: root / name / "bin",
               home: root / name / "home", container: root / name / "made.ct")
  createDir(result.bin)
  createDir(result.home)
  createDir(result.dir / "config")
  createDir(result.dir / "ci")
  let source = result.dir / "main.nim"
  writeFile(source, "quit(42)\n")
  var w = initMultiStreamWriter(result.container, source).get()
  let pathId = w.registerPath(source).get()
  w.registerStep(pathId, 1'u64, []).get()
  w.close().get()
  w.closeCtfs().get()
  result.noSteps = root / name / "no-steps.ct"
  var begun = initMultiStreamWriter(result.noSteps, source).get()
  discard begun.registerPath(source).get()
  begun.close().get()
  begun.closeCtfs().get()

  let record =
    "code=$(cat " & quoteShell(result.dir / "code") & ")\n" &
    "if [ \"$(cat " & quoteShell(result.dir / "writes") & ")\" != yes ]; then\n" &
    "  echo '" & Refusal & "' >&2\n" &
    "  exit \"$code\"\n" &
    "fi\n" &
    "cp " & quoteShell(result.container) & " \"$out\" || exit 99\n" &
    "if [ -e " & quoteShell(result.dir / "nested.sh") & " ]; then\n" &
    "  mv " & quoteShell(result.dir / "nested.sh") & " " &
      quoteShell(result.dir / "inner.sh") & "\n" &
    "  ct record " & quoteShell(result.dir / "inner.sh") & " >" &
      quoteShell(result.dir / "inner-output") & " 2>&1\n" &
    "fi\n" &
    "if [ \"$code\" = killed ]; then kill -9 $$; fi\n" &
    "if [ -e " & quoteShell(result.dir / "refuses-late") & " ]; then\n" &
    "  exit \"$code\"\n" &
    "fi\n"
  # `nim c ... -o:<binary> ... <program>`, and
  # `nim e --trace:<container> <program>`, which records the script
  script(result.bin / "nim",
    "for a in \"$@\"; do\n" &
    "  case \"$a\" in\n" &
    "  -o:*) : > \"${a#-o:}\" ;;\n" &
    "  --trace:*) out=${a#--trace:}; " & record & "exit \"$code\" ;;\n" &
    "  esac\n" &
    "done\n")
  # `ct-mcr record -o <container> -- <program>`
  script(result.bin / "ct-mcr", "out=$3\n" & record & "exit \"$code\"\n")
  # `ct-native-replay recognize --format=json <program>`, which decides that the
  # program is a native one, and
  # `ct-native-replay record --backend mcr -o <container without .ct> <program>`
  writeFile(result.dir / "recognized.json", RecognizedAsC)
  script(result.bin / "ct-native-replay",
    "if [ \"$1\" = recognize ]; then\n" &
    "  cat " & quoteShell(result.dir / "recognized.json") & "; exit\n" &
    "fi\n" &
    "out=\n" &
    "while [ $# -gt 0 ]; do\n" &
    "  if [ \"$1\" = -o ]; then out=$2.ct; fi\n" &
    "  shift\n" &
    "done\n" & record &
    "if [ \"$code\" != silent ]; then\n" &
    "  echo \"$code\" > \"$(dirname \"$out\")/program-exit-code\"\n" &
    "fi\n")
  # `codetracer-bash-recorder --out-dir <folder> <program>` and
  # `codetracer-native-recorder --out-dir <folder> -- <program>`
  script(result.bin / "codetracer-bash-recorder", "out=$2/main.ct\n" & record &
    "exit \"$code\"\n")
  # `ruby codetracer-ruby-recorder --out-dir <folder> <program>`
  script(result.bin / "ruby", "shift\nout=$2/main.ct\n" & record &
    "exit \"$code\"\n")
  script(result.bin / "codetracer-ruby-recorder", "exit 99\n")
  # The second one writes every container in its folder again.
  script(result.bin / "codetracer-native-recorder",
    "out=$2/native-program.ct\n" & record &
    "for f in \"$2\"/*.ct; do\n" &
    "  cp \"$f\" \"$f.new\" && mv \"$f.new\" \"$f\" || exit 99\n" &
    "done\nexit \"$code\"\n")
  writeFile(result.dir / "script.nims", "echo 1\n")
  writeFile(result.dir / "main.sh", "echo 1\n")
  writeFile(result.dir / "main.rb", "puts 1\n")
  # Not run: the stand-ins answer for it. No `#!` line, so it is no script.
  writeFile(result.dir / "native-program", "a native program\n")
  setFilePermissions(result.dir / "native-program",
                     {fpUserRead, fpUserWrite, fpUserExec})
  createSymlink(ctBinary(), result.bin / "ct")
  writeFile(result.dir / "ci" / "ci-run.json",
    "{\"runId\": \"" & RunId & "\", \"tenantId\": \"t\", \"baseUrl\": \"" &
    "http://127.0.0.1:" & $serverPort.load() &
    "\", \"token\": \"\", \"sequenceCounter\": 0}")

proc plan(box: Box; code: string; writes: bool) =
  ## What the recorder does next: with `writes` it makes a recording of a
  ## program that exits with `code`, else it fails with `code` itself. "silent"
  ## is a `ct-native-replay` that does not report the program's code.
  writeFile(box.dir / "code", code)
  writeFile(box.dir / "writes", if writes: "yes" else: "no")

proc runCt(box: Box; args: seq[string]): tuple[output: string, exitCode: int] =
  var cmd = "cd " & quoteShell(box.dir) & " && timeout " & $RunLimitSeconds &
    " env -u CODETRACER_WRAPPER_PID" &
    " PATH=" & quoteShell(box.bin & ":" & getEnv("PATH")) &
    " XDG_CONFIG_HOME=" & quoteShell(box.dir / "config") &
    " CODETRACER_HOME=" & quoteShell(box.home) &
    " CODETRACER_STATE_DIR=" & quoteShell(box.dir / "ci") &
    " CODETRACER_NIM_EXE_PATH=" & quoteShell(box.bin / "nim") &
    " CODETRACER_CT_MCR_CMD=" & quoteShell(box.bin / "ct-mcr") &
    " CODETRACER_RUBY_EXE_PATH=" & quoteShell(box.bin / "ruby") &
    " CODETRACER_RUBY_RECORDER_PATH=" &
      quoteShell(box.bin / "codetracer-ruby-recorder") &
    " CODETRACER_NATIVE_SERVER_RECORDER_PATH=" &
      quoteShell(box.bin / "codetracer-native-recorder") &
    " " & quoteShell(ctBinary())
  for arg in args:
    cmd.add " " & quoteShell(arg)
  execCmdEx(cmd & " 2>&1 </dev/null")

proc record(box: Box; program: string): seq[string] =
  @["record", box.dir / program]

proc ciExec(box: Box; program: string): seq[string] =
  @["ci", "exec", "--record", "--token", "not-a-real-token",
    "--base-url", "http://127.0.0.1:" & $serverPort.load(),
    box.dir / program]

proc stored(box: Box; output: string): bool =
  ## Whether `output` names a recording that the trace store has, as one the
  ## record command made on this machine.
  let id = recordingIdFromOutput(output)
  if id.len == 0:
    return false
  let row = box.runCt(@["trace-metadata", "--id=" & id])
  row.exitCode == 0 and id in row.output and
    "\"ownRecording\":true" in row.output.replace(" ", "")

proc storedFor(box: Box; folder: string): bool =
  ## Whether the trace store has a recording in `folder`.
  let row = box.runCt(@["trace-metadata", "--path=" & expandFilename(folder)])
  row.exitCode == 0 and "\"ownRecording\"" in row.output

suite "ct record exits with the recorded program's exit code":
  let root = getTempDir() / ("ct-record-exit-code-" & $getCurrentProcessId())
  createDir(root)
  registered.open()
  serverThread.createThread(serve)
  while serverPort.load() == 0:
    sleep(5)

  test "the ct binary under test exists":
    check fileExists(ctBinary())

  # `main.nim` takes the ct-mcr route, `native-program` the ct-native-replay one.
  for program in ["main.nim", "native-program"]:
    for viaCi in [false, true]:
      let name = program & (if viaCi: ", ct ci exec --record" else: ", ct record")
      proc command(box: Box): seq[string] =
        if viaCi: box.ciExec(program) else: box.record(program)

      test name & ": a program that exits 42 is stored, and the exit code is 42":
        let box = newBox(root, program & $viaCi & "-42")
        box.plan("42", writes = true)
        let run = box.runCt(box.command)
        checkpoint(run.output)
        check run.exitCode == 42
        check box.stored(run.output)
        if viaCi:
          # The recording was found and registered with the run. That it could
          # not be uploaded does not change the exit code.
          check "could not attach the recorded trace to the run: Upload URL has no host" in run.output

      for code in [139, 255]:
        test name & ": the exit code " & $code & " is passed on as it is":
          let box = newBox(root, program & $viaCi & "-" & $code)
          box.plan($code, writes = true)
          let run = box.runCt(box.command)
          checkpoint(run.output)
          check run.exitCode == code
          check box.stored(run.output)

      test name & ": a program that exits 0 is stored, and the exit code is 0":
        let box = newBox(root, program & $viaCi & "-0")
        box.plan("0", writes = true)
        let run = box.runCt(box.command)
        checkpoint(run.output)
        check run.exitCode == 0
        check box.stored(run.output)

      test name & ": a recorder that writes nothing gives its message and fails":
        let box = newBox(root, program & $viaCi & "-refused")
        box.plan("7", writes = false)
        let run = box.runCt(box.command)
        checkpoint(run.output)
        # `db-backend-record` passes on what `ct-native-replay` failed with.
        check run.exitCode == (if program == "main.nim": 1 else: 7)
        check Refusal in run.output
        check "exited with 7" in run.output or "exit code 7" in run.output
        check recordingIdFromOutput(run.output) == ""

  for program in ["main.nim", "native-program"]:
    test program & ": a recording the program makes itself is not the one attached to the run":
      let box = newBox(root, "nested-" & program)
      box.plan("0", writes = true)
      # The stand-in recorder makes a recording of this script, as a program
      # that runs `ct record` would.
      writeFile(box.dir / "nested.sh", "echo 1\n")
      while registered.tryRecv().dataAvailable: discard
      let run = box.runCt(box.ciExec(program))
      checkpoint(run.output)
      check run.exitCode == 0
      let sent = registered.tryRecv()
      check sent.dataAvailable
      # Received once: `check` evaluates a call it is given twice.
      let second = registered.tryRecv()
      check not second.dataAvailable
      if sent.dataAvailable:
        let id = parseJson(sent.msg)["recordingId"].getStr()
        check id.len > 0 and id == recordingIdFromOutput(run.output)
      # Control: the program's own recording was made too, in the same store.
      let inner = readFile(box.dir / "inner-output")
      checkpoint(inner)
      check box.stored(inner)
      check recordingIdFromOutput(inner) != recordingIdFromOutput(run.output)

  for command in ["exec", "run"]:
    test "ct ci " & command & " --help says that --record uploads the recording":
      let box = newBox(root, "help-" & command)
      let help = box.runCt(@["ci", command, "--help"])
      checkpoint(help.output)
      check help.exitCode == 0
      # The page is wrapped to its width.
      check "Record the command with ct record and upload the recording to the CI run" in
        help.output.splitWhitespace().join(" ")

  test "a recording that ct-native-replay refuses after it wrote it is not stored":
    let box = newBox(root, "refused-late")
    box.plan("78", writes = true)
    writeFile(box.dir / "refuses-late", "")
    let run = box.runCt(box.record("native-program"))
    checkpoint(run.output)
    check run.exitCode == 78
    check recordingIdFromOutput(run.output) == ""

  for program in ["main.nim", "native-program"]:
    test program & ": an earlier recording in the named folder is not taken for a new one":
      let box = newBox(root, "earlier-" & program)
      let folder = box.dir / "out"
      let args = @["record", "-o", folder, box.dir / program]
      box.plan("0", writes = true)
      let first = box.runCt(args)
      checkpoint(first.output)
      check first.exitCode == 0
      check fileExists(folder / "trace.ct")
      box.plan("78", writes = false)
      let second = box.runCt(args)
      checkpoint(second.output)
      check second.exitCode != 0
      check recordingIdFromOutput(second.output) == ""
      check "importing captured trace" notin second.output

  # What is stored, on every route a recording is imported from.
  for (route, options, program) in [
      ("main.nim", newSeq[string](), "main.nim"),
      ("script.nims", newSeq[string](), "script.nims"),
      ("main.sh", newSeq[string](), "main.sh"),
      ("native-program", newSeq[string](), "native-program"),
      ("native-program --server", @["--server"], "native-program")]:
    proc command(box: Box; folder: string): seq[string] =
      @["record"] & options & @["-o", folder, box.dir / program]

    test route & ": a recording is registered from what this run wrote":
      let box = newBox(root, "wrote-" & route.replace(" ", ""))
      let folder = box.dir / "out"
      box.plan("0", writes = true)
      # `--server` takes only a folder without a recording.
      for time in 1 .. (if options.len > 0: 1 else: 2):
        let run = box.runCt(box.command(folder))
        checkpoint(run.output)
        check run.exitCode == 0
        check box.stored(run.output)
        check box.storedFor(folder)

    test route & ": a recording under another name is not taken for this run's":
      let box = newBox(root, "beside-" & route.replace(" ", ""))
      let folder = box.dir / "out"
      createDir(folder)
      copyFile(box.container, folder / "another.ct")
      box.plan("0", writes = true)
      let run = box.runCt(box.command(folder))
      checkpoint(run.output)
      check run.exitCode != 0
      check recordingIdFromOutput(run.output) == ""
      check not box.storedFor(folder)

    for (what, file, code) in [
        ("a recorder that fails", "trace.ct", "78"),
        ("a recorder that writes nothing", "trace.ct", "0"),
        ("a recorder that writes nothing beside another container", "other.ct", "0")]:
      test route & ": " & what & " gives no recording":
        let box = newBox(root, file & code & route.replace(" ", ""))
        let folder = box.dir / "out"
        createDir(folder)
        copyFile(box.container, folder / file)
        box.plan(code, writes = false)
        let run = box.runCt(box.command(folder))
        checkpoint(run.output)
        check run.exitCode != 0
        check recordingIdFromOutput(run.output) == ""
        check not box.storedFor(folder)

  # The recorders that pass on the status of the program they ran.
  for program in ["main.rb", "main.sh", "script.nims"]:
    for code in [1, 42, 139]:
      test program & ": a program that ends with " & $code & " keeps its recording":
        let box = newBox(root, "failed-" & program & $code)
        let folder = box.dir / "out"
        box.plan($code, writes = true)
        let run = box.runCt(@["record", "-o", folder, box.dir / program])
        checkpoint(run.output)
        check run.exitCode == code
        check box.stored(run.output)
        check box.storedFor(folder)
        let id = recordingIdFromOutput(run.output)
        check "the program ended with status " & $code in run.output
        check "Its recording is kept: " & id in run.output
        check "complete" notin run.output
        check ("signal 11" in run.output) == (code == 139)
        # The program's source came with it, as for one that succeeds.
        var sources: seq[string]
        for path in walkDirRec(folder / "files"): sources.add path.extractFilename
        check "main.nim" in sources
        # It is one of the recordings `ct list` shows.
        check id in box.runCt(@["list", "--format=json"]).output

    test program & ": a recorder that kill -9 ends after it wrote keeps the recording":
      let box = newBox(root, "killed-" & program)
      box.plan("killed", writes = true)
      let run = box.runCt(box.record(program))
      checkpoint(run.output)
      check run.exitCode == 137
      check box.stored(run.output)
      check "the program ended with status 137" in run.output
      check "signal 9" in run.output

    test program & ": a program that succeeds is not said to have failed":
      let box = newBox(root, "succeeded-" & program)
      box.plan("0", writes = true)
      let run = box.runCt(box.record(program))
      checkpoint(run.output)
      check run.exitCode == 0
      check box.stored(run.output)
      check "ended with status" notin run.output

    test program & ": with ct ci exec --record the status is the program's too":
      let box = newBox(root, "ci-failed-" & program)
      box.plan("42", writes = true)
      let run = box.runCt(box.ciExec(program))
      checkpoint(run.output)
      check run.exitCode == 42
      check box.stored(run.output)

    # The recorder itself failed: today's error stays, and nothing is stored.
    for what in ["nothing", "a broken file", "a cut-off file", "a file without steps"]:
      test program & ": a recorder that fails and writes " & what & " stores nothing":
        let box = newBox(root, what.replace(" ", "-") & program)
        let folder = box.dir / "out"
        let whole = readFile(box.container)
        case what
        of "a broken file": writeFile(box.container, whole[0 ..< 5] & "not a recording")
        of "a cut-off file": writeFile(box.container, whole[0 ..< whole.len div 2])
        of "a file without steps": copyFile(box.noSteps, box.container)
        else: discard
        box.plan("1", writes = what != "nothing")
        let run = box.runCt(@["record", "-o", folder, box.dir / program])
        checkpoint(run.output)
        check run.exitCode == 1
        check "exited with 1 for" in run.output
        check "no recording is stored" in run.output
        # Damage is said to be damage, not a recorder of another age.
        if what in ["a broken file", "a cut-off file"]:
          check "cannot be read" in run.output
        check recordingIdFromOutput(run.output) == ""
        check not box.storedFor(folder)

    test program & ": an earlier recording is not taken for a failed program's":
      let box = newBox(root, "failed-earlier-" & program)
      let folder = box.dir / "out"
      createDir(folder)
      copyFile(box.container, folder / "trace.ct")
      box.plan("42", writes = false)
      let run = box.runCt(@["record", "-o", folder, box.dir / program])
      checkpoint(run.output)
      check run.exitCode == 1
      check "exited with 42 for" in run.output
      check "was there before this run" in run.output
      check recordingIdFromOutput(run.output) == ""
      check not box.storedFor(folder)

  proc loseBlocks(path: string) =
    ## The container's `steps.dat` points at a block that the file does not
    ## have; its metadata and path table can still be read.
    var data = readFile(path)
    var name = 0'u64
    const Letters = "\0" & "0123456789abcdefghijklmnopqrstuvwxyz./-"
    let member = "steps.dat"
    for i in countdown(member.high, 0): name = name * 40 + uint64(Letters.find(member[i]))
    proc word(value: uint64): string =
      for i in 0 ..< 8: result.add char((value shr (8 * i)) and 0xff)
    var found = false
    for at in countup((if data[5].ord == 6: 24 else: 16), 4096 - 24, 24):
      if data[at + 16 ..< at + 24] == word(name):
        let lost = word((1'u64 shl 63) or 0xFFFFFF'u64)
        for i in 0 ..< 8: data[at + 8 + i] = lost[i]
        found = true
    doAssert found, "no steps.dat in the container"
    writeFile(path, data)

  for (route, options, program) in [("main.nim", newSeq[string](), "main.nim"),
                                    ("native-program --server", @["--server"], "native-program")]:
    for (what, lost) in {"a readable recording is kept": false,
                         "a recording whose blocks are not all in the file is not": true}:
      test route & ", a program that fails: " & what:
        let box = newBox(root, "blocks-" & $lost & route.replace(" ", ""))
        let folder = box.dir / "out"
        if lost: loseBlocks(box.container)
        box.plan("42", writes = true)
        let run = box.runCt(@["record"] & options & @["-o", folder, box.dir / program])
        checkpoint(run.output)
        check run.exitCode == (if lost: 1 else: 42)
        check (recordingIdFromOutput(run.output).len > 0) == not lost
        check box.storedFor(folder) == not lost
        check ("no recording is stored" in run.output) == lost

  test "without a report from ct-native-replay the exit code is 0, as for a program that succeeds":
    let box = newBox(root, "silent")
    let folder = box.dir / "out"
    createDir(folder)
    writeFile(folder / "program-exit-code", "42\n") # an earlier run's
    box.plan("silent", writes = true)
    let run = box.runCt(@["record", "-o", folder, box.dir / "native-program"])
    checkpoint(run.output)
    check run.exitCode == 0
    check box.stored(run.output)

  test "the report is not left in the recording":
    let box = newBox(root, "removed")
    let folder = box.dir / "out"
    box.plan("42", writes = true)
    let run = box.runCt(@["record", "-o", folder, box.dir / "native-program"])
    checkpoint(run.output)
    check run.exitCode == 42
    check fileExists(folder / "trace.ct")
    check not fileExists(folder / "program-exit-code")

  stopServer.store(true)
  joinThread(serverThread)
  removeDir(root)
