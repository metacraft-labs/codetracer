import
  std / [ async, jsffi, json, os, sequtils, strutils ],
  electron_vars, window_routing,
  ../lib/[ jslib, electron_lib ],
  ../[ types ],
  ../../common/[ paths, ct_logging, config_file_write, install_prompt ]

type
  InstallResponseKind* {.pure.} = enum Ok, Problem, Dismissed

  InstallResponse = object
    case kind*: InstallResponseKind
    of Ok, Dismissed:
      discard
    of Problem:
      message*: string

proc installOffer*(): InstallBoxes
proc underWayland(): bool

var
  installResponseResolve: proc(response: InstallResponse)
  installDialogWindow*: JsObject
  process {.importc.}: js

proc createInstallSubwindow*(): js =
    let options = js{
        "width": 700,
        "height": 500,
        "resizable": false,
        "webPreferences": js{
          "nodeIntegration": true,
          "contextIsolation": false,
          "webviewTag": false,
          "spellcheck": false,
          "additionalArguments": [
            cstring(OfferArgument & installOffer().stepNames.join(","))]
        },
        "frame": false,
        "transparent": false,
        }
    # The window that asked, if there is one: at the start there is none.
    # `mainWindow` isn't a window but stands for one, and Electron leaves a
    # parent that isn't a window out without a word.
    let parent = requestingBrowserWindow()
    if not parent.isNil:
      options["parent"] = parent
      # Under Wayland Electron doesn't keep a child in front of its parent but
      # does block a modal one's: the window that asked could cover the dialog
      # and answer nothing.
      if not underWayland():
        options["modal"] = true
    let win = jsnew electron.BrowserWindow(options)

    let url = "file://" & $codetracerExeDir & "/subwindow.html"
    debugPrint "Attempting to load: ", url
    win.loadURL(cstring(url))

    let inDevEnv = nodeProcess.env[cstring"CODETRACER_DEV_TOOLS"] == cstring"1"
    if inDevEnv:
      win.once("ready-to-show", proc() =
        win.webContents.openDevTools(js{"mode": cstring"detach"})
      )

    win.toJs


proc openInstallDialog*() =
  ## Opens the dialog, or brings the open one to the front: there is one at most.
  if not installDialogWindow.isNil:
    installDialogWindow.focus()
    return
  let opened = createInstallSubwindow()
  installDialogWindow = opened
  opened.on(cstring"closed", proc() =
    # However it was closed, the next request opens a new one.
    if installDialogWindow == opened:
      installDialogWindow = nil)

proc onInstallCt*(sender: js, response: js) {.async.} =
  openInstallDialog()

proc onAcpResponse*(sender: js, response: js) {.async.} =
  let resp = cast[cstring](response)

proc askedFile(): string =
  ## Its presence says that the prompt doesn't open by itself any more.
  # `$CODETRACER_HOME/config`, else (as always) `~/.config/codetracer`.
  ctHomeAreaOr(chaConfig, getHomeDir() / ".config" / "codetracer") /
    "dont_ask_again.txt"

proc rememberNotToAsk() =
  infoPrint "remembering to not ask again for installation"
  let written = writeConfigFile(askedFile(), "dont_ask_again=true")
  if not written.ok:
    warnPrint "install: cannot remember the choice: ", written.message

proc onDismissCtFrontend*(sender: js, dontAskAgain: bool) {.async.} =
  # very important, otherwise we might try to send a message to it
  # and we get a object is destroyed error or something similar
  installDialogWindow = nil

  if dontAskAgain:
    rememberNotToAsk()
  if not installResponseResolve.isNil:
    installResponseResolve(InstallResponse(kind: InstallResponseKind.Dismissed))

proc tellDialog(data: JsObject) =
  if not installDialogWindow.isNil:
    installDialogWindow.webContents.send("CODETRACER::ct-install-status", data)

type StepReports = ref object
  ## What the dialog has been told of the steps.
  hidden: seq[string]   ## steps whose reports aren't passed on
  open: string          ## the step that has started and not ended, or ""
  done: seq[string]     ## those that ended, one way or the other
  allWell: bool
  anyCompleted: bool
  fatal: bool           ## `ct` ended at a step that the others need

proc report(reports: StepReports; step, status, message: string) =
  if step in reports.hidden:
    return
  if status == "started":
    reports.open = step
  else:
    if reports.open == step: reports.open = ""
    reports.done.add step
    if status in ["failed", StatusCancelled]: reports.allWell = false
    if status == "completed": reports.anyCompleted = true
  tellDialog(js{
    "kind": cstring"step",
    "step": cstring(step),
    "status": cstring(status),
    "message": cstring(message),
  })

proc forwarder(reports: StepReports): proc(line: cstring) =
  ## Passes the JSON progress lines of ``ct install --json`` on to the dialog.
  ## Other lines come from the programs it starts and are ignored.
  result = proc(line: cstring) =
    let text = $line
    if not text.startsWith("{"):
      return
    try:
      let parsed = parseJson(text)
      if parsed{"fatal"}.getBool:
        reports.fatal = true
      reports.report(parsed["step"].getStr, parsed["status"].getStr,
                     parsed["message"].getStr)
    except CatchableError:
      discard  # Ignore malformed JSON.

proc existsHere(path: string): bool = fs.existsSync(cstring(path))

proc variable(name: cstring): string =
  let value = nodeProcess.env[name]
  if value.isNil or value.toJs.isUndefined: "" else: $value

proc underWayland(): bool =
  variable("WAYLAND_DISPLAY").len > 0 or variable("XDG_SESSION_TYPE") == "wayland"

proc installOffer*(): InstallBoxes =
  ## The boxes that the prompt has for this installation.
  offeredBoxes(
    linux = $nodeProcess.platform == "linux",
    hasBpfPrograms = existsHere(codetracerPrefix & "/share/monitor.bpf.o"),
    fromAppImage = variable("APPIMAGE").len > 0,
    ctOnPath = findOnPath("ct", variable("PATH"), codetracerPrefix & "/bin",
                          existsHere).len > 0)

proc isTrue(value: JsObject): bool {.importjs: "(# === true)".}

proc tickedBoxes(response: js): InstallBoxes =
  ## Only a real `true` ticks a box; a text such as "false" doesn't.
  proc on(name: cstring): bool = isTrue(response[name])
  InstallBoxes(path: on("path"), desktop: on("desktop"), bpf: on("bpf"),
               agentHarbor: on("agent-harbor"))

proc onInstallCtFrontend*(sender: js, response: js) {.async.} =
  let offered = installOffer()
  let boxes = both(tickedBoxes(response), offered)
  let reports = StepReports(allWell: true)

  # Step 1, as the user: everything but BPF. Of BPF this run can only say that it
  # was skipped, and a box that wasn't shown needs no line.
  for step in ["path", "desktop", "bpf", "agent-harbor"]:
    if step notin offered.stepNames or (step == "bpf" and boxes.bpf):
      reports.hidden.add step
  let run = await readProcessOutputStreaming(
    codetracerExe, userArguments(boxes).mapIt(cstring(it)), reports.forwarder)
  let isOk = run.exitCode == 0
  # A step that failed and said so doesn't keep the next ones from running.
  let ranThrough = isOk or
    (not reports.allWell and reports.open.len == 0 and not reports.fatal)
  if not isOk and reports.allWell:
    # It ended without saying which step failed, or never started.
    reports.report(
      (if reports.open.len > 0: reports.open else: "ct install"), "failed",
      (if run.spawnError.len > 0: $run.spawnError
       else: "it ended with exit status " & $run.exitCode))

  # Step 2, as the administrator: BPF, which needs root for setcap.
  if ranThrough and boxes.bpf:
    reports.hidden = @["path", "desktop", "agent-harbor"]
    reports.report("bpf", "started", "")
    let pkexec = findOnPath(AdministratorProgram, variable("PATH"), "", existsHere)
    var problem = administratorProblem(-1, "it is not installed")
    if pkexec.len > 0:
      let privileged = await readProcessOutputStreaming(
        cstring(pkexec),
        (@[$codetracerExe] & administratorArguments()).mapIt(cstring(it)),
        reports.forwarder)
      problem = administratorProblem(privileged.exitCode, $privileged.spawnError)
    if "bpf" notin reports.done:
      reports.report("bpf", problem.status, problem.message)

  # Send completion event to the subwindow.
  let ending = promptResult(reports.allWell, reports.anyCompleted)
  if ending == "ok":
    # The offer belongs to the first run, also when a box was left empty.
    rememberNotToAsk()
  tellDialog(js{"kind": cstring"done", "status": cstring(ending)})
  if installDialogWindow.isNil:
    echo "Installation prompt: ", ending

proc foundInstalled(config: Config): bool =
  if not config.skipInstall:
    if process.platform == "win32".toJs:
      # On Windows there is no shell-launcher or .desktop install step;
      # the binary is already usable from the build directory.
      return true
    elif process.platform == "darwin".toJs:
      # `install_utils.shellLaunchersDir`'s rule (common/ct_home).
      let ctLaunchersPath = cstring(
        ctDataDirIgnoringXdg() / "shell-launchers" / "ct")
      return fs.existsSync(ctLaunchersPath)
    else:
      let defaultDataHome =
        getEnv("HOME") / ".local/share"
      let dataHome =
        getEnv("XDG_DATA_HOME", defaultDataHome)
      let defaultDirs =
        "/usr/local/share:/usr/share"
      let dataDirsCstring =
        getEnv("XDG_DATA_DIRS", defaultDirs)
          .split(cstring":")
      let dataDirs = dataDirsCstring.mapIt($it)

      # If we find the desktop file then it's
      # installed by the package manager.
      for d in @[dataHome] & dataDirs:
        if fs.existsSync(d / "applications/codetracer.desktop"):
          return true
      return false
  else:
    return true

proc isCtInstalled*(config: Config): bool =
  when defined(server):
    return true
  else:
    return foundInstalled(config)

proc promptAtStart*(config: Config): bool =
  ## Whether the prompt opens by itself when the desktop starts: `ct` isn't
  ## installed, and the user has neither installed something from the prompt
  ## without a failure nor said not to be asked again. Only the start asks this:
  ## `onInstallCt`, which a notice's "Install" button calls, always opens it.
  not foundInstalled(config) and not fs.existsSync(cstring(askedFile()))

proc waitForResponseFromInstall*: Future[InstallResponse] {.async.} =
  return newPromise() do (resolve: proc(response: InstallResponse)):
    installResponseResolve = resolve
