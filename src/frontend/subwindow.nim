when defined(ctWeb):
  {.error: "subwindow.nim drives a SECOND APPLICATION WINDOW over Electron's " &
           "inter-process channel. " &
           "It is absent from a web build because the capability is absent: " &
           "`capMultiWindow` is not in `capabilities.webCapabilities`, and the " &
           "web profile's degradation for it already says a second window is a " &
           "second tab against the same session. This is a capability the " &
           "platform does not have, not a call site awaiting migration — a " &
           "facade arm here would promise a window a tab cannot open. Ask " &
           "`ctPlatform().can(capMultiWindow)` before offering the action." .}

import
  std/[ jsffi, strformat, strutils ],
  kdom, paths,
  ../common/install_prompt

proc processArguments(): seq[cstring] {.importjs: "(process.argv.slice())".}

proc offeredHere(): InstallBoxes =
  ## The boxes that the main process found fit for this installation
  ## (`index/install.installOffer`).
  for argument in processArguments():
    if ($argument).startsWith(OfferArgument):
      return boxesNamed(($argument)[OfferArgument.len .. ^1])

let offered = offeredHere()
var ticked = offered
var dontAskChecked = false

type
  StepInfo = object
    ## Tracks the status of one install step for the progress display.
    step: string      ## e.g. "path", "desktop", "bpf", "agent-harbor"
    status: string    ## "started", "completed", "failed", "skipped", "cancelled"
    message: string   ## Human-readable description

var installSteps: seq[StepInfo] = @[]
var installOverallStatus = ""  ## "", "installing", "ok", "problem", "nothing"

var electron* {.importc.}: JsObject
let ipc = electron.ipcRenderer

proc closeWindow() {.importjs: "window.close()".}

proc onDismiss() =
  ipc.send("CODETRACER::dismiss-ct-frontend", dontAskChecked.toJs)

  closeWindow()

proc renderSubwindow()

proc onInstall() =

  let options = js{
    "path": ticked.path,
    "desktop": ticked.desktop,
    "bpf": ticked.bpf,
    "agent-harbor": ticked.agentHarbor,
  }

  ipc.send("CODETRACER::install-ct-frontend", options)
  installOverallStatus = "installing"
  renderSubwindow()

proc stepDisplayName(step: string): string =
  ## Returns a user-friendly label for each install step.
  case step
  of "path": "PATH setup"
  of "desktop": "Desktop file"
  of "bpf": "BPF monitoring"
  of "agent-harbor": "Agent Harbor"
  else: step

proc stepStatusIcon(status: string): string =
  case status
  of "started": "..."
  of "completed": "OK"
  of "failed": "FAILED"
  of "skipped": "skipped"
  of StatusCancelled: "cancelled"
  else: ""

proc showsMessage(step: StepInfo): bool =
  ## Why something wasn't done; and for Agent Harbor, when it was asked for, the
  ## command that installs it.
  step.status in ["failed", StatusCancelled] or
    (step.status == "skipped" and step.step == "agent-harbor" and
      ticked.agentHarbor)

proc appendText(parent: Node, value: string) =
  parent.appendChild(document.createTextNode(cstring(value)))

proc newElement(tag: cstring, className: cstring = cstring""): Element =
  result = document.createElement(tag)
  if className != cstring"":
    result.setAttribute(cstring"class", className)

proc newTextElement(tag: cstring, className: cstring, value: string): Element =
  result = newElement(tag, className)
  result.appendText(value)

proc appendInfoTooltip(parent: Node, lines: openArray[string]) =
  let icon = newTextElement(cstring"span", cstring"info-icon", "ⓘ ")
  let tooltip = newElement(cstring"div", cstring"custom-tooltip")
  for i, line in lines:
    if i > 0:
      tooltip.appendChild(document.createElement(cstring"br"))
    tooltip.appendText(line)
  icon.appendChild(tooltip)
  parent.appendChild(icon)

proc checkmarkBox(): Node =
  ## The visible box of the shared checkbox; its tick follows the input's
  ## `:checked` (checkmark.styl).
  result = document.createElement(cstring"span")
  result.setAttribute(cstring"class", cstring"ct-checkmark")
  result.setAttribute(cstring"aria-hidden", cstring"true")

proc appendCheckboxOption(
    parent: Node,
    labelText: string,
    checked: bool,
    onToggle: proc(),
    tooltipLines: openArray[string],
  ) =
  # The shared checkbox (styles/components/checkmark.styl): the real input,
  # visually hidden, and the design system's box beside it.
  let label = document.createElement(cstring"label")
  label.setAttribute(cstring"class", cstring"ct-checkmark-field")
  let input = document.createElement(cstring"input")
  input.setAttribute(cstring"type", cstring"checkbox")
  input.setAttribute(cstring"class", cstring"ct-checkmark-input")
  input.checked = checked
  input.addEventListener(cstring"click", proc(ev: Event) =
    onToggle()
  )
  label.appendChild(input)
  label.appendChild(checkmarkBox())
  label.appendText(labelText)
  label.appendInfoTooltip(tooltipLines)
  parent.appendChild(label)

proc newActionButton(className, label: cstring, action: proc()): Element =
  result = newTextElement(cstring"button", className, $label)
  result.addEventListener(cstring"click", proc(ev: Event) =
    action()
  )

proc installStatusView: Node =
  result = newElement(cstring"div", cstring"dialog-install-status")
  if installSteps.len == 0 and installOverallStatus == "installing":
    result.appendChild(newTextElement(
      cstring"div",
      cstring"dialog-install-status-installing",
      "Installing..."
    ))
  else:
    for step in installSteps:
      let statusClass = "install-step-" & step.status
      let stepNode = newElement(cstring"div", cstring(fmt"install-step {statusClass}"))
      stepNode.appendChild(newTextElement(cstring"span", cstring"step-icon", stepStatusIcon(step.status)))
      stepNode.appendText(" ")
      stepNode.appendChild(newTextElement(cstring"span", cstring"step-name", stepDisplayName(step.step)))
      if step.message.len > 0 and step.showsMessage:
        stepNode.appendText(" ")
        stepNode.appendChild(newTextElement(cstring"span", cstring"step-message", step.message))
      result.appendChild(stepNode)
    if installOverallStatus == "ok":
      result.appendChild(newTextElement(
        cstring"div",
        cstring"dialog-install-status-ok",
        "Installation complete."
      ))
    elif installOverallStatus == "problem":
      result.appendChild(newTextElement(
        cstring"div",
        cstring"dialog-install-status-problem",
        "Not everything was installed."
      ))
    elif installOverallStatus == "nothing":
      result.appendChild(newTextElement(
        cstring"div",
        cstring"dialog-install-status-installing",
        "Nothing was installed."
      ))

proc dialogBox(): Node =
  echo "codetracerPrefix: ", codetracerPrefix
  result = document.createElement(cstring"div")

  let box = newElement(cstring"div", cstring"dialog-box")
  result.appendChild(box)

  let header = newElement(cstring"div", cstring"dialog-header")
  let icon = document.createElement(cstring"img")
  icon.setAttribute(cstring"src", cstring"./public/resources/shared/codetracer_welcome_logo.svg")
  icon.setAttribute(cstring"class", cstring"dialog-icon")
  header.appendChild(icon)
  box.appendChild(header)

  let content = newElement(cstring"div", cstring"dialog-content")
  for i, line in promptHeadline(installOverallStatus):
    if i > 0:
      content.appendChild(document.createElement(cstring"br"))
    content.appendText(line)
  box.appendChild(content)

  if installOverallStatus == "":
    let options = newElement(cstring"div", cstring"dialog-options")
    if offered.desktop:
      options.appendCheckboxOption(
        "Add CodeTracer to my start menu",
        ticked.desktop,
        proc() = ticked.desktop = not ticked.desktop,
        [
          "This will install a .desktop file in ~/.local/share/applications",
          "which will exec the binary you ran this executable with"
        ]
      )
    if offered.path:
      options.appendCheckboxOption(
        "Add the ct command to my PATH",
        ticked.path,
        proc() = ticked.path = not ticked.path,
        [
          "This will create a symlink to the current executable in ~/.local/bin"
        ]
      )
    if offered.bpf:
      options.appendCheckboxOption(
        "Enable BPF process monitoring (requires admin password)",
        ticked.bpf,
        proc() = ticked.bpf = not ticked.bpf,
        [
          "Sets up BPF capabilities for process tree monitoring.",
          "Requires sudo for initial setup. Can be skipped and configured later."
        ]
      )
    if offered.agentHarbor:
      options.appendCheckboxOption(
        "Show how to install Agent Harbor",
        ticked.agentHarbor,
        proc() = ticked.agentHarbor = not ticked.agentHarbor,
        [
          "Agent Harbor adds AI-powered debugging.",
          "Its installer asks questions, so it runs in a terminal: the command follows."
        ]
      )
    box.appendChild(options)

    let actions = newElement(cstring"div", cstring"dialog-actions")
    actions.appendChild(newActionButton(cstring"install-btn", cstring"Install", onInstall))
    actions.appendChild(newActionButton(cstring"dismiss-btn", cstring"Dismiss", onDismiss))
    box.appendChild(actions)

    let askAgain = newElement(cstring"div", cstring"dialog-options dialog-ask-again")
    let askLabel = document.createElement(cstring"label")
    askLabel.setAttribute(cstring"class", cstring"ct-checkmark-field")
    askLabel.appendText("Don't ask me again!")
    let askInput = document.createElement(cstring"input")
    askInput.setAttribute(cstring"type", cstring"checkbox")
    askInput.setAttribute(cstring"class", cstring"ct-checkmark-input")
    askInput.checked = dontAskChecked
    askInput.addEventListener(cstring"click", proc(ev: Event) =
      dontAskChecked = not dontAskChecked
    )
    askLabel.appendChild(askInput)
    askLabel.appendChild(checkmarkBox())
    askAgain.appendChild(askLabel)
    box.appendChild(askAgain)
  else:
    box.appendChild(installStatusView())
    # Also while it installs: the dialog has no frame to close it by.
    let actions = newElement(cstring"div", cstring"dialog-actions")
    actions.appendChild(newActionButton(cstring"dismiss-btn", cstring"Close", onDismiss))
    box.appendChild(actions)

proc main(): Node =
  result = document.createElement(cstring"div")
  result.appendChild(dialogBox())

proc renderSubwindow() =
  let root = document.getElementById(cstring"ROOT")
  if root.isNil:
    return
  root.innerHTML = cstring""
  root.appendChild(main())

proc onCtInstallStatus(sender: js, data: js) =
  ## Handles install progress events from the main process.
  ## Accepts two formats:
  ##   - Step event: {kind: "step", step: "...", status: "...", message: "..."}
  ##   - Done event: {kind: "done", status: "ok"|"problem"|"nothing"}
  let kind = $cast[cstring](data["kind"])
  if kind == "step":
    let info = StepInfo(
      step: $cast[cstring](data["step"]),
      status: $cast[cstring](data["status"]),
      message: $cast[cstring](data["message"]),
    )
    # Update existing step or append new one.
    var found = false
    for i in 0 ..< installSteps.len:
      if installSteps[i].step == info.step:
        installSteps[i] = info
        found = true
        break
    if not found:
      installSteps.add(info)
  elif kind == "done":
    installOverallStatus = $cast[cstring](data["status"])
  renderSubwindow()

ipc.on("CODETRACER::ct-install-status", onCtInstallStatus)

renderSubwindow()
