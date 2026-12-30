## record_program_run_test.nim
##
## The project's Run in the native front-ends (`host/native_test_host`) opens
## the recording of a program that failed. `ct record` exits with the recorded
## program's code, so the `recordingId:` line says whether there is a
## recording, and the exit code does not.
##
## A `/bin/sh` script stands in for `ct`: what is tested is how its answer is
## read. `record_exit_code_test.nim` runs the real one.
##
## Compile and run:
##   nim c -r src/tests/cli/record_program_run_test.nim

import std/[os, strutils, unittest]
import ../../frontend/viewmodel/host/native_test_host
import ../../frontend/viewmodel/viewmodels/[desktop_test_host, edit_mode_toolbar,
  replay_open_setting, test_results_vm]

const RecordingId = "01a23e5b-0d31-7a9d-a598-148edb298c55"

suite "the project's Run reads the recording from the recordingId line":
  let root = getTempDir() / ("ct-program-run-" & $getCurrentProcessId())
  createDir(root)

  proc runWith(body: string): tuple[refusal: string, ended: bool,
                                      opened: seq[string], note: string] =
    ## Run the project with a `ct` that does `body`.
    let ct = root / "ct"
    writeFile(ct, "#!/bin/sh\n" & body)
    setFilePermissions(ct, {fpUserRead, fpUserWrite, fpUserExec})
    var opened: seq[string]
    let h = newNativeTestHost(createTestResultsVM(),
      projectRoot = proc(): string = root,
      ctBinary = proc(): string = ct,
      resolveFolder = proc(id: string): string = root / id,
      openFolder = proc(testId, recordingId, folder: string;
                        policy: TraceOpenPolicy): string =
        opened.add recordingId
        "")
    let refusal = h.host.runProgramIn(topNewTab, ToolbarButton(enabled: true))
    var waits = 0
    while not h.poll() and waits < 1000:
      sleep(10)
      inc waits
    (refusal, not h.running, opened, h.note)

  test "a failed program's recording is opened":
    let ran = runWith("echo 'recordingId:" & RecordingId & "'\nexit 42\n")
    check ran.refusal == "" and ran.ended
    check ran.opened == @[RecordingId]
    check "exit code" notin ran.note

  test "a program ended by a signal has its recording opened too":
    let ran = runWith("echo 'recordingId:" & RecordingId & "'\nexit 139\n")
    check ran.refusal == "" and ran.ended
    check ran.opened == @[RecordingId]

  test "a program that succeeded is opened as before":
    let ran = runWith("echo 'recordingId:" & RecordingId & "'\n")
    check ran.refusal == "" and ran.ended
    check ran.opened == @[RecordingId]

  test "with no recording the recorder's reason and the exit code are shown":
    let ran = runWith("echo 'no such recorder' >&2\nexit 1\n")
    check ran.refusal == "" and ran.ended
    check ran.opened.len == 0
    check "no such recorder" in ran.note
    check "exit code 1" in ran.note

  removeDir(root)
