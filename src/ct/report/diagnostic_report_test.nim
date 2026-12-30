## diagnostic_report_test.nim — a report is assembled locally, saved only with
## the parts selected, and removed after 30 days.
##
## Subject: `src/ct/report/diagnostic_report.nim`, against the real filesystem
## in a scratch directory of its own; nothing is mocked. The saved file is
## unpacked with the same `zip` module `ct` uses to read archives, and its
## contents are compared with what was selected.

import std/[json, options, os, sequtils, strutils, times, unittest]
import diagnostic_report
import ../utilities/zip

let scratch = getTempDir() / ("ct-report-test-" & $getCurrentProcessId())
let root = scratch / "reports"
let base = parseTime("2026-12-09T10:00:00Z", "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())

proc freshScratch() =
  removeDir(scratch)
  createDir(scratch)

proc unpacked(zipPath: string): string =
  result = scratch / ("unpacked-" & zipPath.extractFilename)
  removeDir(result)
  createDir(result)
  unzipIntoFolder(zipPath, result)

proc failingLog(lines: int): string =
  result = scratch / "replay-server.log"
  var text = ""
  for i in 1 .. lines:
    text.add "line " & $i & "\n"
  text.add "connecting with password=hunter2 to 10.1.2.3\n"
  writeFile(result, text)

suite "assembling a report":
  setup: freshScratch()

  test "the default parts are written and listed, the optional ones are not":
    let m = createReport(root, base, 0xabc123,
      some(FailureInfo(component: "replay-server", exit: "signal 11",
                       logPath: failingLog(10))))
    check m.id == "20261209-100000-abc123"
    check m.entries.mapIt(it.part) == @[rpVersions, rpPlatform, rpFailure]
    check m.entries.allIt(it.byDefault and it.size > 0)
    let dir = reportDir(root, m.id)
    for f in ["manifest.json", "versions.json", "platform.json", "failure.json"]:
      check fileExists(dir / f)
    check not fileExists(dir / "environment.txt")

  test "the platform part names no host and no user":
    let m = createReport(root, base, 1)
    let platform = readFile(reportDir(root, m.id) / "platform.json")
    check getEnv("USER").len == 0 or getEnv("USER") notin platform
    check "hostname" notin platform.toLowerAscii
    for key in ["os", "osVersion", "cpu", "displayServer"]:
      check parseJson(platform).hasKey(key)

  test "the failure part holds the last 200 log lines, scrubbed":
    let m = createReport(root, base, 2,
      some(FailureInfo(component: "replay-server", exit: "exit code 101",
                       logPath: failingLog(300))))
    let failure = parseFile(reportDir(root, m.id) / "failure.json")
    check failure["component"].getStr == "replay-server"
    check failure["exit"].getStr == "exit code 101"
    let tail = failure["logTail"].getElems.mapIt(it.getStr)
    check tail.len == FailureLogLines
    check tail[0] == "line 102"
    check tail[^1] == "connecting with password=<secret> to <ipv4>"
    check "hunter2" notin readFile(reportDir(root, m.id) / "failure.json")

  test "recording and environment are listed only when given, never by default":
    let rec = scratch / "trace-7"
    createDir(rec)
    writeFile(rec / "trace.bin", "0123456789")
    let m = createReport(root, base, 3, recording = rec,
                         environment = [("B", "2"), ("A", "1")])
    let optional = m.entries.filterIt(it.part in {rpRecording, rpEnvironment})
    check optional.len == 2
    check optional.allIt(not it.byDefault)
    check optional.filterIt(it.part == rpRecording)[0].size == 10
    check readFile(reportDir(root, m.id) / "environment.txt") == "A=1\nB=2\n"

  test "the manifest reads back as it was written":
    let m = createReport(root, base, 4)
    let back = readManifest(root, m.id)
    check back.id == m.id
    check back.created == m.created
    check back.entries == m.entries

  test "a report id that is not one is refused before it touches a path":
    for bad in ["", "..", "../x", "20261209-100000-abc12g", "x/20261209-100000-abc123"]:
      expect ReportError:
        discard readManifest(root, bad)

suite "saving a report":
  setup: freshScratch()

  test "only the selected parts are written, with a manifest listing them":
    let rec = scratch / "trace-8"
    createDir(rec)
    writeFile(rec / "trace.bin", "data")
    let m = createReport(root, base, 5,
      some(FailureInfo(component: "replay-server", exit: "signal 6")),
      recording = rec, environment = [("SECRET", "x")])
    let dest = scratch / "out.zip"
    let written = saveReport(root, m.id, dest, DefaultParts)
    check written == @[rpVersions, rpPlatform, rpFailure]
    let dir = unpacked(dest)
    check fileExists(dir / "versions.json")
    check fileExists(dir / "failure.json")
    check not fileExists(dir / "environment.txt")
    check not dirExists(dir / "recording")
    let manifest = parseFile(dir / "manifest.json")
    check manifest["parts"].getElems.mapIt(it["part"].getStr) ==
      @["versions", "platform", "failure"]

  test "a part the user ticks is included, the recording as a copy":
    let rec = scratch / "trace-9"
    createDir(rec)
    writeFile(rec / "trace.bin", "data")
    let m = createReport(root, base, 6, recording = rec,
                         environment = [("K", "v")])
    let dest = scratch / "all.zip"
    discard saveReport(root, m.id, dest,
                       {rpVersions, rpRecording, rpEnvironment})
    let dir = unpacked(dest)
    check readFile(dir / "recording" / "trace.bin") == "data"
    check readFile(dir / "environment.txt") == "K=v\n"
    check not fileExists(dir / "platform.json")

  test "nothing is written over an existing file":
    let m = createReport(root, base, 7)
    let dest = scratch / "taken.zip"
    writeFile(dest, "mine")
    expect ReportError:
      discard saveReport(root, m.id, dest, DefaultParts)
    check readFile(dest) == "mine"

  test "the manifest shows the selection":
    let m = createReport(root, base, 8, environment = [("K", "v")])
    let text = formatManifest(m, DefaultParts)
    check "[x] versions" in text
    check "[ ] environment" in text
    check text.startsWith("Report " & m.id)

suite "keeping reports for 30 days":
  setup: freshScratch()

  test "a report older than 30 days is removed, a newer one is kept":
    let old = createReport(root, base - initDuration(days = 31), 9)
    let recent = createReport(root, base - initDuration(days = 29), 10)
    check sweepReports(root, base) == @[old.id]
    check reportIds(root) == @[recent.id]

  test "a report whose manifest is unreadable is judged by its id":
    let old = createReport(root, base - initDuration(days = 40), 11)
    writeFile(reportDir(root, old.id) / ManifestFile, "{not json")
    check sweepReports(root, base) == @[old.id]

  test "nothing to sweep is not an error":
    check sweepReports(scratch / "none", base).len == 0

removeDir(scratch)
