## report_cli_test.nim — `ct report`'s commands over a real scratch directory.
##
## Subject: `runReportCommand` in `src/ct/report/report_cli.nim`, the whole
## command without the process's streams, so each case reads exactly what
## `ct report` would print and the exit code it would return.

import std/[os, strutils, times, unittest]
import report_cli, diagnostic_report

let scratch = getTempDir() / ("ct-report-cli-test-" & $getCurrentProcessId())
let root = scratch / "reports"
let now = parseTime("2026-12-09T10:00:00Z", "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())

proc runWith(nonce: uint32; args: varargs[string]): CliResult =
  runReportCommand(root, @args, now, nonce)

proc run(args: varargs[string]): CliResult =
  runWith(1'u32, args)

suite "ct report":
  setup:
    removeDir(scratch)
    createDir(scratch)

  test "create prints the manifest, the defaults ticked, and how to save it":
    let r = run("create")
    check r.code == 0
    check r.errors == ""
    check "[x] versions" in r.output
    check "[x] platform" in r.output
    check "Nothing has been sent" in r.output
    check "ct report save 20261209-100000-000001 <file>" in r.output
    check reportIds(root) == @["20261209-100000-000001"]

  test "create with a failure lists the failure part":
    let log = scratch / "c.log"
    writeFile(log, "boom\n")
    let r = run("create", "--component", "replay-server", "--exit",
                "signal 11", "--log", log)
    check r.code == 0
    check "[x] failure" in r.output

  test "save writes the defaults; --include and --exclude change the set":
    discard run("create", "--environment")
    let id = reportIds(root)[0]
    let plain = run("save", id, scratch / "a.zip")
    check plain.code == 0
    check "[ ] environment" in plain.output
    check ("Saved to " & (scratch / "a.zip")) in plain.output
    let more = run("save", id, scratch / "b.zip", "--include", "environment",
                   "--exclude", "platform")
    check more.code == 0
    check "[x] environment" in more.output
    check "[ ] platform" in more.output

  test "usage errors exit 2 and name the problem":
    check run().code == 2
    check run("create", "--component", "x").code == 2
    check "unknown part 'bogus'" in run("save", "x", "y", "--include", "bogus").errors
    check run("frobnicate").code == 2

  test "a report that is not there exits 1 and says so":
    let r = run("save", "20261209-100000-00000f", scratch / "c.zip")
    check r.code == 1
    check "no report" in r.errors
    check not fileExists(scratch / "c.zip")

  test "list and delete":
    discard runWith(2'u32, "create")
    discard runWith(3'u32, "create")
    check run("list").output == "20261209-100000-000002\n20261209-100000-000003\n"
    check run("delete", "20261209-100000-000002").code == 0
    check run("list").output == "20261209-100000-000003\n"

  test "every command first removes reports older than 30 days":
    discard runReportCommand(root, @["create"], now - initDuration(days = 31), 4)
    check reportIds(root).len == 1
    check run("list").output == ""

removeDir(scratch)
