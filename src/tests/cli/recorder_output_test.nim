## recorder_output_test.nim
##
## `ct record` and `ct record-test` read the recording id from the recorder's
## `recordingId:` marker. Until 2026-10-12 `recordTest` read `lines[^2]`
## behind `lines.len > 0`, so one line of output read `lines[-1]` and raised
## an `IndexDefect` (codetracer-pm
## `issues/2026-09-29-record-test-reads-lines-2-behind-a-length-1-guard.md`),
## and a traced program's trailing output after the marker hid it.
##
## Mocking justification (workspace policy on mock objects): none. The helper
## is pure and is called with the strings a recorder prints.
##
## Compile and run:
##   nim c -r src/tests/cli/recorder_output_test.nim

import std/[os, strutils, unittest]
import ../../ct/trace/[recorder_output, recorder_output_files]

suite "recordingIdFromOutput":
  test "a marker followed by a newline is found":
    check recordingIdFromOutput("building...\nrecordingId: 42\n") == "42"

  test "output that holds no marker reports none instead of raising":
    check recordingIdFromOutput("") == ""
    check recordingIdFromOutput("\n") == ""
    check recordingIdFromOutput("error: build failed\n") == ""

  test "a marker on the only line, without a newline, is found":
    check recordingIdFromOutput("recordingId: 7") == "7"

  test "the traced program's output after the marker does not hide it":
    check recordingIdFromOutput("board\nrecordingId: 1\n---------\n") == "1"

  test "the last marker wins":
    check recordingIdFromOutput("recordingId: old\nrecordingId: new\n") == "new"

  test "a marker without an id reports none":
    check recordingIdFromOutput("recordingId:\n") == ""

  test "surrounding whitespace is not part of the id":
    check recordingIdFromOutput("recordingId:   abc  \r\n") == "abc"

suite "recordTestFailureSentence":
  test "the recorder's own sentence on stdout reaches the failure text":
    ## The measured case: Noir on the desktop, before `ct record-test` had a
    ## Noir route; the sentence is the one every language without a route
    ## still prints.
    let sentence = recordTestFailureSentence(1, "",
      "Assuming recording language LangNoir: currently `ct record-test` " &
      "not supported for this db-based language\n", "", "")
    check sentence.startsWith(RecordTestErrorStem)
    check "not supported for this db-based language" in sentence
    check sentence.endsWith("(exit code 1)")

  test "stderr is preferred over stdout when it has something":
    let sentence = recordTestFailureSentence(2, "", "progress...\n",
      "fatal: loader could not open libfoo.so\n", "")
    check "libfoo.so" in sentence
    check "progress" notin sentence

  test "only the last lines are kept, and the length is bounded":
    var noisy = ""
    for i in 0 ..< 50:
      noisy.add "line " & $i & " " & repeat("x", 100) & "\n"
    noisy.add "error: the real reason\n"
    let sentence = recordTestFailureSentence(1, "", noisy, "", "")
    check "error: the real reason" in sentence
    check "line 0 " notin sentence
    check sentence.len <= RecordTestErrorStem.len + RecorderDetailMaxChars +
                          "… (exit code 1)".len

  test "a recorder that said nothing still yields a sentence with the status":
    check recordTestFailureSentence(1, "", "", "\n  \n", "") ==
      RecordTestErrorStem & "the recorder gave no reason (exit code 1)"
    check recordTestFailureSentence(-1, "SIGKILL", "", "", "") ==
      RecordTestErrorStem & "the recorder gave no reason (ended by signal SIGKILL)"

  test "a recorder that could not be started says so":
    check recordTestFailureSentence(-1, "", "", "", "spawn ct ENOENT") ==
      RecordTestErrorStem & "could not be started: spawn ct ENOENT"

suite "a recording is what the run wrote":
  const Container = "\xC0\xDE\x72\xAC\xE2"   # what a container begins with

  proc leftBy(earlier: openArray[string];
              written: openArray[string]): string =
    ## A folder that holds the files `earlier`, and a run that writes the
    ## files `written` there: the earlier file that is still part of the
    ## recording, by its name in the folder, or `""`.
    let dir = getTempDir() / ("ct-written-after-" & $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    for name in earlier:
      createDir((dir / name).parentDir)
      writeFile(dir / name, Container)
    let before = recordingFilesIn(dir)
    for name in written:
      createDir((dir / name).parentDir)
      writeFile(dir / name, Container & " of this run")
    let left = fileFromBefore(before, dir)
    if left.len > 0: left.relativePath(dir) else: ""

  test "a file is new when it was not there, or is not the same one":
    let dir = getTempDir() / ("ct-written-after-file-" & $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    writeFile(dir / "trace.ct", Container)
    let before = recordingFilesIn(dir)
    check not before.writtenAfter(dir / "trace.ct")
    check not before.writtenAfter(dir / "missing.ct")
    # The folder can be spelled in another way.
    check not recordingFilesIn(dir & "/./").writtenAfter(dir / "trace.ct")
    check fileFromBefore(before, dir & "/") == dir / "trace.ct"
    writeFile(dir / "new.ct", Container)
    check before.writtenAfter(dir / "new.ct")
    # The same size and content, in another file.
    moveFile(dir / "new.ct", dir / "trace.ct")
    check before.writtenAfter(dir / "trace.ct")

  test "a folder that was empty, and a container written again":
    check leftBy([], ["trace.ct"]) == ""
    check leftBy(["trace.ct"], ["trace.ct"]) == ""
    check leftBy([], ["trace-1/main.ct"]) == ""

  test "a container the run did not write":
    check leftBy(["trace.ct"], []) == "trace.ct"
    check leftBy(["other.ct"], []) == "other.ct"
    check leftBy(["other.ct"], ["trace.ct"]) == "other.ct"
    check leftBy(["trace-1/main.ct"], []) == "trace-1" / "main.ct"
    check leftBy(["other/main.ct"], ["trace.bin"]) == "other" / "main.ct"

  test "an rr trace or a session the run did not write":
    check leftBy(["rr/version"], ["trace.ct"]) == "rr" / "version"
    check leftBy(["rr/version"], ["trace.ct", "rr/version"]) == ""
    check leftBy(["latest-trace"], ["trace.ct"]) == "latest-trace"
    check leftBy(["version", "events"], ["trace.ct"]) == "events"
    check leftBy(["session.toml"], ["trace.ct"]) == "session.toml"

  test "an event file, or its metadata, the run did not write":
    check leftBy(["trace.bin"], []) == "trace.bin"
    check leftBy(["trace_metadata.json"], ["trace.bin"]) == "trace_metadata.json"

  test "a folder that holds a recording":
    proc heldIn(names: openArray[string]): string =
      let dir = getTempDir() / ("ct-recording-among-" & $getCurrentProcessId())
      removeDir(dir)
      createDir(dir)
      defer: removeDir(dir)
      for name in names:
        createDir((dir / name).parentDir)
        writeFile(dir / name, Container)
      let held = recordingAmong(recordingFilesIn(dir))
      if held.len > 0: held.relativePath(dir) else: ""

    check heldIn([]) == ""
    check heldIn(["version", "main.nim", "trace_metadata.json"]) == ""
    check heldIn(["session.toml"]) == "session.toml"
    check heldIn(["trace.bin"]) == "trace.bin"
    check heldIn(["rr/version", "rr/events"]) == "rr" / "events"
    check heldIn(["one/a.ct", "two/b.ct"]) == "one" / "a.ct"

  test "files that are no part of the recording":
    check leftBy(["version"], ["trace.ct"]) == ""
    check leftBy(["rr/mmap_hardlink_1_ls"], ["trace.ct"]) == ""
    check leftBy(["trace.bin", "main.nim"], ["trace.ct"]) == ""
    check leftBy(["trace-1/main.ct"], ["trace.ct"]) == ""

suite "Bug #1: non-zero MCR exit with valid trace.ct is preserved":
  test "shouldPreserveNonZeroMcrTrace preserves non-empty trace.ct on failing test exit":
    check shouldPreserveNonZeroMcrTrace(exitCode = 1, traceExists = true, traceSize = 4096)
    check shouldPreserveNonZeroMcrTrace(exitCode = 134, traceExists = true, traceSize = 128)
    check not shouldPreserveNonZeroMcrTrace(exitCode = 0, traceExists = true, traceSize = 4096)
    check not shouldPreserveNonZeroMcrTrace(exitCode = 1, traceExists = false, traceSize = 0)
    check not shouldPreserveNonZeroMcrTrace(exitCode = 1, traceExists = true, traceSize = 0)

  test "shouldAcceptRecordedTrace accepts imported recordingId even when target exited non-zero":
    check shouldAcceptRecordedTrace(0, "01a23e5b-0d31-7a9d-a598-148edb298c55")
    check shouldAcceptRecordedTrace(1, "01a23e5b-0d31-7a9d-a598-148edb298c55")
    check not shouldAcceptRecordedTrace(1, "")
    check not shouldAcceptRecordedTrace(1, "   ")

suite "a recording found by process id is this run's only when it is new enough":
  const Id = "01a23e5b-0d31-7a9d-a598-148edb298c55"
  const MadeMs = 1796342484273.0
    ## The first 48 bits of `Id`.

  test "an id made at the start or later is this run's":
    check recordingMadeSince(Id, MadeMs)
    check recordingMadeSince(Id, MadeMs - 1000.0)

  test "an older id belongs to an earlier process with the same number":
    check not recordingMadeSince(Id, MadeMs + 1.0)

  test "text that is no id is never this run's":
    check not recordingMadeSince("", 0.0)
    check not recordingMadeSince("01a23e5b", 0.0)
    check not recordingMadeSince("not-a-recording-id", 0.0)

suite "another process's exit code is passed on as it is":
  test "quit gets a number it takes whose low 8 bits are the code":
    for code in [0, 1, 42, 127, 128, 130, 139, 255]:
      let given = exitCodeToQuitWith(code)
      when defined(posix):
        check given in -128 .. 127
        check (given and 0xff) == code
      else:
        check given == code

  test "-1, which a recorder gives for a program a signal ended, stays -1":
    check exitCodeToQuitWith(-1) == -1
