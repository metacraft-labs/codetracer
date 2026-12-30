## Tests of ``agentHarborStep``, the part of ``ct install``: what is downloaded, what is started and what
## the user is told.  No network and no real installer: ``PATH`` holds a stand-in
## ``curl`` and nothing else, and what it "downloads" is a stand-in installer.
##
## Each case runs it in a process of its own, this program
## again, so that what reaches the user's terminal is seen as well.
##
## Compile and run:
##   nim c -r src/common/agent_harbor_install_test.nim

import std/[json, os, osproc, strtabs, strutils, unittest]
import agent_harbor_install, install_progress

const ChildVar = "CT_AGENT_HARBOR_INSTALL_TEST_CHILD"

if existsEnv(ChildVar):
  agentHarborStep(newInstallReporter(jsonMode = getEnv(ChildVar) == "json"))
  quit(0)

when defined(posix):
  const
    # Both write with the shell's own commands: there is no other on PATH.
    Curl = """#!/bin/sh
echo run >> "$STAND_IN/curl-runs"
out=
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2 ;; esac
  shift
done
send() { while IFS= read -r line; do printf '%s\n' "$line"; done < "$STAND_IN/served"; }
if [ -n "$out" ]; then
  "$STAND_IN_LS" -ld "${out%/*}" > "$STAND_IN/folder"
  send > "$out"
else send; fi
read -r status later < "$STAND_IN/curl-statuses"
[ -z "$later" ] || echo "$later" > "$STAND_IN/curl-statuses"
[ "$status" = 0 ] || echo "curl: ($status) stand-in reason" >&2
exit "$status"
"""
    Begin = """#!/bin/sh
echo "$# options: $*" >> "$STAND_IN/installer-runs"
echo "the installer's own text"
"""
    Install = """
echo '#!/bin/sh' > "$STAND_IN/bin/ah"
"$STAND_IN_CHMOD" +x "$STAND_IN/bin/ah"
"""

  type Outcome = object
    output: string
    said: string       ## the last line, the step's result
    ok: bool
    folder: string     ## the mode of the folder that was downloaded to
    downloads: int
    runs: seq[string]  ## the options of each start of the installer

  var cases = 0
  let root = getTempDir() / "ct-agent-harbor-install-test-" & $getCurrentProcessId()

  proc linesOf(file: string): seq[string] =
    if fileExists(file): readFile(file).strip.splitLines else: @[]

  proc install(served: string; curlStatuses = "0"; withCurl = true;
               json = false; removable = true): Outcome =
    inc cases
    let folder = root / $cases
    createDir(folder / "bin")
    createDir(folder / "tmp")
    if withCurl:
      writeFile(folder / "bin" / "curl", Curl)
      setFilePermissions(folder / "bin" / "curl", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(folder / "served", served)
    writeFile(folder / "curl-statuses", curlStatuses & "\n")
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs(): env[key] = value
    env["PATH"] = folder / "bin"
    env["TMPDIR"] = folder / "tmp"
    env["STAND_IN"] = folder
    env["STAND_IN_CHMOD"] = findExe("chmod", followSymlinks = false)  # allowed: the test's own tool
    env["STAND_IN_LS"] = findExe("ls", followSymlinks = false)  # allowed: the test's own tool
    env[ChildVar] = if json: "json" else: "text"
    # A umask under which others in the user's group may write.
    let (output, status) = execCmdEx(
      "umask 002; exec " & quoteShell(getAppFilename()), env = env)
    checkpoint output
    doAssert status == 0
    result.output = output
    result.said = output.strip.splitLines[^1]
    result.ok = result.said == "Agent Harbor is installed"
    result.folder = linesOf(folder / "folder").join
    result.downloads = linesOf(folder / "curl-runs").len
    result.runs = linesOf(folder / "installer-runs")
    # Nothing of the download is left behind.
    for kind, path in walkDir(folder / "tmp"):
      if not removable:
        setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
        continue
      checkpoint "left behind: " & path
      check false

  suite "ct install's Agent Harbor step":
    test "a failed download starts nothing, and is not called installed":
      let got = install("", curlStatuses = "6")
      check not got.ok
      check got.runs.len == 0
      check got.downloads == 3
      check "was not downloaded" in got.said
      check "(6) stand-in reason" in got.said
      check "successfully" notin got.output

    test "a download that was cut off is not started":
      let got = install(Begin, curlStatuses = "18")
      check not got.ok
      check got.runs.len == 0
      check "was not downloaded" in got.said

    test "an empty answer and a web page are not started":
      for served in ["", "<html>sign in</html>\n"]:
        let got = install(served)
        check not got.ok
        check "was not downloaded" in got.said

    test "without curl it says so":
      let got = install(Begin & Install, withCurl = false)
      check not got.ok
      check "curl is not installed" in got.said

    test "the installer runs once, without options, and the user sees its text":
      let got = install(Begin & Install)
      check got.ok
      check got.downloads == 1
      check got.runs == @["0 options:"]
      check "the installer's own text" in got.output

    test "the download is tried again, the installer isn't":
      let got = install(Begin & Install, curlStatuses = "6 18 0")
      check got.ok
      check got.downloads == 3
      check got.runs.len == 1

    test "an installer that ends with an error is started once, and its status is said":
      let got = install(Begin & "exit 7\n")
      check not got.ok
      check got.downloads == 1
      check got.runs.len == 1
      check "exit status 7" in got.said
      check "the installer's own text" in got.output
      check "internet" notin got.said and "downloaded" notin got.said

    test "a user who answers no isn't told that something failed":
      # The installer ends with status 1 then.
      let got = install(Begin & "exit 1\n")
      check not got.ok
      check got.runs.len == 1
      check "was not installed" in got.said
      for word in ["fail", "error", "internet", "retry"]:
        check word notin got.output.toLowerAscii

    test "an installer that ends well without installing isn't called installed":
      let got = install(Begin & "exit 0\n")
      check not got.ok
      check got.runs.len == 1
      check "`ah` is not on PATH" in got.said

    test "nobody else may write where the installer lies":
      let got = install(Begin & Install)
      checkpoint got.folder
      check got.folder.startsWith("drwx------")

    test "a folder that can't be removed doesn't undo an installation":
      let got = install(
        Begin & Install & "\"$STAND_IN_CHMOD\" 500 \"${0%/*}\"\n", removable = false)
      check got.ok

    test "with --json nothing is downloaded or started, and the command is named":
      # The control: the same stand-ins are reached without it.
      let control = install(Begin & Install)
      check control.downloads == 1 and control.runs.len == 1
      let got = install(Begin & Install, json = true)
      check got.downloads == 0
      check got.runs.len == 0
      # One line, the result: nothing was "started".
      check got.output.strip.splitLines.len == 1
      let event = parseJson(got.said)
      check event["step"].getStr == "agent-harbor"
      check event["status"].getStr == "skipped"
      check event["fatal"].getBool == false
      check "was not installed" in event["message"].getStr
      # Agent Harbor alone: the other steps are on unless they are switched off.
      check ("`ct install --agent-harbor --path=false --desktop=false " &
        "--bpf=false` in a terminal") in event["message"].getStr

  removeDir(root)
else:
  suite "ct install's Agent Harbor step":
    test "the installer is a shell script":
      skip()
