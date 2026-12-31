## install_prompt_run_test.nim
##
## THE FIRST-RUN INSTALLATION PROMPT DOES WHAT ITS BOXES SAY, and says what
## became of it: the main process's real handler (`index/install.nim`,
## `onInstallCtFrontend`), started once per case in a node process of its own,
## as `codetracerExe` and `PATH` are read when the program starts.
##
## Two stand-ins, both shell scripts in a scratch folder: `ct`, which writes down
## its arguments and prints the progress lines of the case, and `pkexec`, which
## does the same and never asks for a password. The dialog is an object that
## prints what it is sent. Every case has a home folder of its own; the cases
## about the next start run several node processes with one.
##
## Linux only: the other systems have other boxes.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under node).

import std/[jsffi, strutils, unittest]
import ../index/install
from ../types import Config

proc variable(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc jsonText(value: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc jsonParse(text: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc print(line: cstring) {.importjs: "require('fs').writeSync(1, # + '\\n')".}
proc leave() {.importjs: "process.exit(0)".}

if variable("CT_PROMPT_TEST_START").len > 0:
  # Another start of the desktop: does the prompt open by itself?
  let skip = variable("CT_PROMPT_TEST_START") == cstring"skipInstall"
  print(cstring("ASKS " & $promptAtStart(Config(skipInstall: skip))))
  leave()
elif variable("CT_PROMPT_TEST_DISMISS").len > 0:
  discard onDismissCtFrontend(js{},
    variable("CT_PROMPT_TEST_DISMISS") == cstring"dont ask again")
  print("DISMISSED")
  leave()
elif variable("CT_PROMPT_TEST_BOXES").len > 0:
  # The case itself.
  installDialogWindow = js{
    "webContents": js{
      "send": proc(channel: cstring, data: JsObject) =
        print(cstring("DIALOG " & $jsonText(data)))
        if data["kind"].to(cstring) == cstring"done": leave()
    }
  }
  discard onInstallCtFrontend(js{}, jsonParse(variable("CT_PROMPT_TEST_BOXES")))
else:
  proc scratchFolder(): cstring {.importjs:
    "(require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-prompt-')))".}
  proc makeFolder(path: cstring) {.importjs: "require('fs').mkdirSync(#, {recursive: true})".}
  proc removeFolder(path: cstring) {.importjs: "require('fs').rmSync(#, {recursive: true, force: true})".}
  proc writeProgram(path, text: cstring) {.importjs: "require('fs').writeFileSync(#, #, {mode: 0o755})".}
  proc readIfThere(path: cstring): cstring {.importjs:
    "(function(p){ const fs = require('fs'); return fs.existsSync(p) ? fs.readFileSync(p, 'utf8') : ''; })(#)".}
  proc runAgain(what, value, home, prefix, path: cstring): cstring {.importjs: """(function(what, value, home, prefix, path) {
    const env = Object.assign({}, process.env,
      {[what]: value, CODETRACER_PREFIX: prefix, PATH: path, HOME: home, XDG_DATA_DIRS: home + '/none'});
    for (const name of ['APPIMAGE', 'CODETRACER_HOME', 'XDG_DATA_HOME', 'XDG_CONFIG_HOME']) delete env[name];
    const ran = require('child_process').spawnSync(process.execPath, [__filename],
      {env: env, encoding: 'utf8', timeout: 60000});
    return ran.stdout + (ran.status === 0 ? '' : '\nEXIT ' + ran.status + ' ' + ran.stderr);
  })(#, #, #, #, #)""".}

  proc newHome(): string =
    ## The account of one user, with the folder that the desktop's start makes.
    result = $scratchFolder()
    makeFolder(cstring(result & "/.config/codetracer"))

  proc asksAtNextStart(home: string; config = "shipped"): bool =
    let output = $runAgain("CT_PROMPT_TEST_START", cstring(config), cstring(home),
                           cstring(home & "/none"), cstring(home & "/none"))
    checkpoint("next start: " & output)
    # The answer is there: a process that died doesn't count as "no".
    doAssert ("ASKS true" in output) != ("ASKS false" in output), output
    "ASKS true" in output

  proc dismiss(home: string; dontAskAgain: bool) =
    let output = $runAgain("CT_PROMPT_TEST_DISMISS",
      cstring(if dontAskAgain: "dont ask again" else: "later"), cstring(home),
      cstring(home & "/none"), cstring(home & "/none"))
    doAssert "DISMISSED" in output and "EXIT" notin output, output

  type Outcome = object
    ctRuns, pkexecRuns: seq[string]  ## the arguments of each start
    steps: seq[tuple[step, status, message: string]]
    done: string

  func last(got: Outcome; step: string): string =
    ## What the dialog shows of ``step`` in the end.
    for (name, status, _) in got.steps:
      if name == step: result = status

  func messageOf(got: Outcome; step: string): string =
    for (name, _, message) in got.steps:
      if name == step: result = message

  func line(step, status: string; message = ""; fatal = false): string =
    "echo '{\"step\":\"" & step & "\",\"status\":\"" & status &
      "\",\"message\":\"" & message & "\",\"fatal\":" & $fatal & "}'\n"

  func boxes(path = false; desktop = false; bpf = false; agentHarbor = false): string =
    "{\"path\":" & $path & ",\"desktop\":" & $desktop & ",\"bpf\":" & $bpf &
      ",\"agent-harbor\":" & $agentHarbor & "}"

  func whenOn(step: string): string =
    ## `ct` reports a step that is switched on as completed, else as skipped.
    "case \" $* \" in *\" --" & step & "=true \"*) " & line(step, "completed") &
      ";; *) " & line(step, "skipped") & ";; esac\n"

  const CtDoesAll = whenOn("path") & whenOn("desktop") &
    line("bpf", "skipped") & line("agent-harbor", "skipped", "Run it in a terminal.")

  proc prompt(boxes: string; ct = CtDoesAll; bpfPrograms = false;
              pkexec = ""; ctOnPath = false; home = ""): Outcome =
    let folder = $scratchFolder()
    let account = if home.len > 0: home else: folder & "/home"
    makeFolder(cstring(account & "/.config/codetracer"))
    let prefix = folder & "/prefix"
    let tools = folder & "/tools"
    makeFolder(cstring(prefix & "/bin"))
    makeFolder(cstring(prefix & "/share"))
    makeFolder(cstring(tools))
    func program(name, body: string): string =
      "#!/bin/sh\necho \"$*\" >> '" & folder & "/" & name & "-runs'\n" & body
    writeProgram(cstring(prefix & "/bin/ct"), cstring(program("ct", ct)))
    if bpfPrograms:
      writeProgram(cstring(prefix & "/share/monitor.bpf.o"), "")
    if pkexec.len > 0:
      writeProgram(cstring(tools & "/pkexec"), cstring(program("pkexec", pkexec)))
    if ctOnPath:
      writeProgram(cstring(tools & "/ct"), cstring("#!/bin/sh\n"))
    let output = $runAgain("CT_PROMPT_TEST_BOXES", cstring(boxes),
      cstring(account), cstring(prefix), cstring(tools))
    checkpoint(output)
    for outputLine in output.splitLines:
      if not outputLine.startsWith("DIALOG "): continue
      let data = jsonParse(cstring(outputLine["DIALOG ".len .. ^1]))
      if data["kind"].to(cstring) == cstring"done":
        result.done = $data["status"].to(cstring)
      else:
        result.steps.add ($data["step"].to(cstring), $data["status"].to(cstring),
                          $data["message"].to(cstring))
    proc runsOf(name: string): seq[string] =
      let runs = ($readIfThere(cstring(folder & "/" & name & "-runs"))).strip
      if runs.len > 0: runs.splitLines else: @[]
    result.ctRuns = runsOf("ct")
    result.pkexecRuns = runsOf("pkexec")
    removeFolder(cstring(folder))

  suite "the first-run installation prompt, run":
    test "an unticked box is switched off, a ticked one is on":
      for bits in 0 .. 7:
        let (path, desktop, harbor) =
          ((bits and 1) != 0, (bits and 2) != 0, (bits and 4) != 0)
        let got = prompt(boxes(path = path, desktop = desktop, agentHarbor = harbor))
        check got.ctRuns == @["install --path=" & $path & " --desktop=" & $desktop &
          " --bpf=false --agent-harbor=" & $harbor & " --json"]
        # Agent Harbor's step only names a command.
        check got.done == (if path or desktop: "ok" else: "nothing")

    test "only a real true ticks a box":
      let got = prompt("{\"path\":\"false\",\"desktop\":\"\",\"bpf\":\"true\"," &
        "\"agent-harbor\":1}", bpfPrograms = true, pkexec = line("bpf", "completed"))
      check got.ctRuns == @["install --path=false --desktop=false --bpf=false " &
        "--agent-harbor=false --json"]
      check got.pkexecRuns.len == 0
      check got.done == "nothing"

    test "a build without the BPF programs never asks for the password":
      let got = prompt(boxes(path = true, bpf = true), pkexec = line("bpf", "completed"))
      check got.ctRuns.len == 1
      check got.pkexecRuns.len == 0
      check got.last("bpf") == ""
      check got.done == "ok"

    test "with them BPF is set up by the administrator, and nothing else is":
      let got = prompt(boxes(path = true, bpf = true), bpfPrograms = true,
        pkexec = line("path", "skipped") & line("bpf", "started") & line("bpf", "completed"))
      check got.pkexecRuns.len == 1
      if got.pkexecRuns.len == 1:
        check got.pkexecRuns[0].endsWith("/prefix/bin/ct install --path=false " &
          "--desktop=false --bpf=true --agent-harbor=false --json")
      check got.last("bpf") == "completed"
      check got.last("path") == "completed"
      check got.done == "ok"

    test "a password that wasn't given is not 'skipped' and not complete":
      let got = prompt(boxes(bpf = true), bpfPrograms = true, pkexec = "exit 126\n")
      check got.last("bpf") == "cancelled"
      check "password was not given" in got.messageOf("bpf")
      check got.done == "problem"

    test "neither is a program that wasn't started, or that failed":
      for (pkexec, said) in [
          ("exit 127\n", "refused, or the program could not be started"),
          ("", "pkexec could not be started"),
          (line("bpf", "failed", "setcap failed"), "setcap failed"),
          ("exit 0\n", "without a result")]:
        let got = prompt(boxes(bpf = true), bpfPrograms = true, pkexec = pkexec)
        check got.last("bpf") == "failed"
        check said in got.messageOf("bpf")
        check got.done == "problem"

    test "a step that never ended is said to have failed, and BPF isn't tried":
      let got = prompt(boxes(desktop = true, bpf = true), bpfPrograms = true,
        ct = line("desktop", "started") & "exit 1\n", pkexec = line("bpf", "completed"))
      check got.last("desktop") == "failed"
      check "exit status 1" in got.messageOf("desktop")
      check got.pkexecRuns.len == 0
      check got.done == "problem"

    test "a step that failed and said why doesn't keep BPF from being set up":
      let got = prompt(boxes(desktop = true, bpf = true), bpfPrograms = true,
        ct = line("desktop", "started") & line("desktop", "failed", "no folder") & "exit 1\n",
        pkexec = line("bpf", "completed"))
      check got.last("desktop") == "failed"
      check got.messageOf("desktop") == "no folder"
      check got.pkexecRuns.len == 1
      check got.last("bpf") == "completed"
      check got.done == "problem"

    test "a step that the others need does":
      let got = prompt(boxes(path = true, bpf = true), bpfPrograms = true,
        ct = line("path", "failed", "no folder", fatal = true) & "exit 1\n",
        pkexec = line("bpf", "completed"))
      check got.last("path") == "failed"
      check got.pkexecRuns.len == 0
      check got.done == "problem"

    test "\"Don't ask me again\" holds over the next start":
      let home = newHome()
      check asksAtNextStart(home)
      dismiss(home, dontAskAgain = true)
      check not asksAtNextStart(home)
      removeFolder(cstring(home))

    test "a plain Dismiss doesn't":
      let home = newHome()
      dismiss(home, dontAskAgain = false)
      check asksAtNextStart(home)
      removeFolder(cstring(home))

    test "after an installation without the start menu it isn't offered again":
      let home = newHome()
      let got = prompt(boxes(path = true), home = home)
      check got.done == "ok"
      check not asksAtNextStart(home)
      removeFolder(cstring(home))

    test "after an Install that installed nothing it is":
      let home = newHome()
      let got = prompt(boxes(agentHarbor = true), home = home)
      check got.done == "nothing"
      check asksAtNextStart(home)
      removeFolder(cstring(home))

    test "after a failed step it is":
      let home = newHome()
      let got = prompt(boxes(path = true, desktop = true), home = home,
        ct = line("path", "completed") & line("desktop", "failed", "no folder") & "exit 1\n")
      check got.done == "problem"
      check asksAtNextStart(home)
      removeFolder(cstring(home))

    test "with a start menu entry, or skipInstall, it isn't offered":
      let home = newHome()
      check not asksAtNextStart(home, config = "skipInstall")
      makeFolder(cstring(home & "/.local/share/applications"))
      writeProgram(cstring(home & "/.local/share/applications/codetracer.desktop"), "")
      check not asksAtNextStart(home)
      removeFolder(cstring(home))

    test "a ct that is on PATH already gets no link beside it":
      let got = prompt(boxes(path = true, desktop = true), ctOnPath = true)
      check got.ctRuns.len == 1
      if got.ctRuns.len == 1:
        check "--path=false" in got.ctRuns[0]
        check "--desktop=true" in got.ctRuns[0]

    test "the dialog gets the command for Agent Harbor":
      let got = prompt(boxes(agentHarbor = true))
      check got.last("agent-harbor") == "skipped"
      check got.messageOf("agent-harbor") == "Run it in a terminal."
