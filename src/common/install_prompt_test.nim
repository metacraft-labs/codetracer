## Tests of ``install_prompt``. The main process that uses it is run by
## ``frontend/tests/install_prompt_run_test.nim``.
##
## Compile and run:
##   nim c -r src/common/install_prompt_test.nim

import std/[strutils, unittest]
import install_progress, install_prompt

suite "the first-run installation prompt":
  test "every step is passed by name, whatever is ticked":
    for bits in 0 .. 15:
      let boxes = InstallBoxes(path: (bits and 1) != 0, desktop: (bits and 2) != 0,
        bpf: (bits and 4) != 0, agentHarbor: (bits and 8) != 0)
      check userArguments(boxes) == @["install", "--path=" & $boxes.path,
        "--desktop=" & $boxes.desktop, "--bpf=false",
        "--agent-harbor=" & $boxes.agentHarbor, "--json"]
      check boxesNamed(boxes.stepNames.join(",")) == boxes
    check administratorArguments() == @["install", "--path=false",
      "--desktop=false", "--bpf=true", "--agent-harbor=false", "--json"]

  test "the steps have the names that ct install reports them by":
    check InstallBoxes(path: true, desktop: true, bpf: true, agentHarbor: true).stepNames ==
      @[$stepPath, $stepDesktop, $stepBpf, $stepAgentHarbor]

  test "what is offered":
    func offered(bpf = false; appImage = false; onPath = false): string =
      offeredBoxes(true, bpf, appImage, onPath).stepNames.join(",")
    check offered(appImage = true) == "path,desktop,agent-harbor"
    check offered(appImage = true, onPath = true) == "path,desktop,agent-harbor"
    # A .deb or an .rpm.
    check offered(onPath = true) == "desktop,agent-harbor"
    check offered(bpf = true) == "path,desktop,bpf,agent-harbor"
    check offeredBoxes(false, true, false, false).stepNames == @["path"]
    # macOS, where the prompt opens whatever `ct` is on PATH: never without a box.
    check offeredBoxes(false, false, false, true).stepNames == @["path"]

  test "only what installed something is called complete":
    check promptResult(allWell = true, anyCompleted = true) == "ok"
    check promptResult(allWell = true, anyCompleted = false) == "nothing"
    for completed in [false, true]:
      check promptResult(allWell = false, anyCompleted = completed) == "problem"

  test "the headline asks only before the installation":
    check promptHeadline("") ==
      @["CodeTracer is not installed.", "Do you want to install it now?"]
    var said: seq[string]
    for status in ["installing", promptResult(true, true),
                   promptResult(true, false), promptResult(false, true)]:
      check promptHeadline(status).len == 1
      check promptHeadline(status)[0] notin said
      said.add promptHeadline(status)[0]
    check said[1] == "CodeTracer is installed."

  test "a box that isn't offered isn't carried out":
    let all = InstallBoxes(path: true, desktop: true, bpf: true, agentHarbor: true)
    check both(all, InstallBoxes(desktop: true)) == InstallBoxes(desktop: true)
    check both(InstallBoxes(), all) == InstallBoxes()

  test "a cancelled password, a refusal and a program that didn't start differ":
    check administratorProblem(126, "").status == StatusCancelled
    var said: seq[string]
    for (code, error) in [(126, ""), (127, ""), (-1, "ENOENT"), (0, ""), (3, "")]:
      let (status, message) = administratorProblem(code, error)
      check status == (if code == 126: StatusCancelled else: "failed")
      check message notin said
      said.add message
    check "ENOENT" in said[2]
    check "exit status 3" in said[4]

  test "only absolute folders are searched, and not the program's own":
    proc everywhere(path: string): bool = true
    proc nowhere(path: string): bool = false
    check findOnPath("ct", "bin::.:/opt/ct/bin/:/usr/bin", "/opt/ct/bin", everywhere) ==
      "/usr/bin/ct"
    check findOnPath("ct", "bin::.:/opt/ct/bin", "/opt/ct/bin", everywhere) == ""
    check findOnPath("ct", "/usr/bin", "", nowhere) == ""
