import
  kdom,
  ui_imports

import std/json
import isonim/web/web_renderer
from isonim/core/owner import onCleanup
from isonim/web/dom_api import nil
import ./panel_host
import ./key_router
from ../viewmodel/session_vm import SessionViewModel
import ../viewmodel/viewmodels/shell_vm
import ../viewmodel/viewmodels/terminal_groups_vm
import ../viewmodel/views/isonim_shell_view

# ---------------------------------------------------------------------------
# THE SHELL PANE (CodeTracer-Shell.md §7.7): the shared model, drawn by the
# shared view, its shell behind the main process.
#
# The pane is the panel host's (`PanelHostKinds`): GoldenLayout's factory
# mounts `renderShellPanel` over the tab session's `shellVM`. This module
# gives that model its process side — `CODETRACER::shell-session-*` to the
# main process, which runs `ct shell-session` (`index/shell_sessions`) — and
# the browser behaviour around the view: the pane's size in cells, the focus.
# The xterm.js terminal below stays for the agents' embedded terminals
# (`agent_activity.addTerminal`), which write into it and run nothing.
# ---------------------------------------------------------------------------

var shellPaneIds: seq[(ShellVM, cstring)]
var shellPaneCounter = 0
var externalShellSessionHandler*: proc(id: cstring; msg: JsonNode): bool
  ## Optional hook for `ui/terminal_output` live PTY sessions sharing the main
  ## process's `CODETRACER::shell-session-*` IPC channel.

proc shellPaneId(vm: ShellVM): cstring =
  for (v, id) in shellPaneIds:
    if v == vm: return id
  inc shellPaneCounter
  result = cstring("shell-pane-" & $shellPaneCounter)
  shellPaneIds.add((vm, result))

proc toJsStringArray(xs: seq[string]): JsObject =
  result = newJsObject()
  {.emit: "`result` = [];".}
  for x in xs:
    let s = cstring(x)
    {.emit: "`result`.push(`s`);".}

proc toJsEnvPairs(pairs: seq[(string, string)]): JsObject =
  result = newJsObject()
  {.emit: "`result` = [];".}
  for (k, v) in pairs:
    let ks = cstring(k)
    let vs = cstring(v)
    {.emit: "`result`.push([`ks`, `vs`]);".}

proc wireShellHost(vm: ShellVM; launch: TerminalLaunchSpec = TerminalLaunchSpec();
                   useLaunchSpec = false) =
  ## The model's process side on the desktop: the main process's session.
  if not vm.host.start.isNil:
    return
  let id = shellPaneId(vm)
  let spec = launch
  let forwardSpec = useLaunchSpec
  vm.host.start = proc(cols, rows: int): string =
    if forwardSpec:
      data.ipc.send "CODETRACER::shell-session-start",
        js{
          id: id,
          cols: cols,
          rows: rows,
          cwd: cstring(spec.cwd),
          shell: cstring(spec.command),
          args: toJsStringArray(spec.args),
          env: toJsEnvPairs(spec.extraEnv),
        }
    else:
      data.ipc.send "CODETRACER::shell-session-start",
        js{id: id, cols: cols, rows: rows, cwd: cstring""}
    ""
  vm.host.input = proc(bytes: string) =
    let text = cstring(bytes)
    data.ipc.send "CODETRACER::shell-session-input", js{id: id, data: text}
  vm.host.resize = proc(cols, rows: int) =
    data.ipc.send "CODETRACER::shell-session-resize",
      js{id: id, cols: cols, rows: rows}
  vm.host.stop = proc() =
    data.ipc.send "CODETRACER::shell-session-stop", js{id: id}
  vm.openRecording = proc(a: ShellAction): string =
    # The desktop opens a recording by its index id, in a new tab of this
    # window (the "tab" newTracePolicy, `index/traces.onOpenTraceInTab`).
    if a.recordingId.len == 0:
      return "the recording reported no id"
    let traceId = cstring(a.recordingId)
    data.ipc.send "CODETRACER::open-trace-in-tab", js{traceId: traceId}
    ""

proc resolveShellTabForHost*(host: dom_api.Element;
                             session: SessionViewModel): TerminalTab =
  ## The terminal tab a Shell pane (GoldenLayout component id = tab id) shows.
  ## Id 0 is the session's own shell: after it was closed, the reopened pane
  ## gets a fresh one (`adoptInitialTab` never adopts a stopped shell or one
  ## another tab owns). Any other id a saved layout brought back gets its own
  ## new terminal (`restoreTab`), never another tab's shell.
  if session.isNil or session.terminalGroupsVM.isNil:
    return nil
  let tgvm = session.terminalGroupsVM
  if tgvm.tabIdTaken.isNil:
    # Terminal tabs share `Content.Shell` ids with the agents' embedded
    # terminals (`agent_activity`): a new tab never takes one in use.
    tgvm.tabIdTaken = proc(id: int): bool =
      data.ui.componentMapping[Content.Shell].hasKey(id)
  let compId = panelHostComponentId(host)
  if compId == 0:
    if tgvm.tabById(0).isNil:
      discard tgvm.adoptInitialTab(session.shellVM)
  elif tgvm.tabById(compId).isNil:
    discard tgvm.restoreTab(compId)
  tgvm.tabById(compId)

proc closeShellTabInSession*(session: SessionViewModel; tabId: int) =
  ## Called on explicit GoldenLayout tab close (never on drag-drop reparenting).
  if session.isNil or session.terminalGroupsVM.isNil:
    return
  let tab = session.terminalGroupsVM.tabById(tabId)
  if tab.isNil:
    return
  let vm = tab.shellVM
  # `closeTab` stops the session and marks the VM exited at once, so its
  # pane id can go now: nothing will route a key to it again, and a reopened
  # Shell pane gets a fresh tab (and a new pane id) of its own.
  discard session.terminalGroupsVM.closeTab(tabId, stopProcess = true)
  var i = 0
  while i < shellPaneIds.len:
    if shellPaneIds[i][0] == vm:
      shellPaneIds.delete(i)
    else:
      inc i

proc onShellSessionMessage*(sender: js; response: JsObject) =
  ## One line of a pane's session (`index/shell_sessions`), into its model.
  let id = response["id"].to(cstring)
  for (vm, vid) in shellPaneIds:
    if vid == id:
      try:
        vm.receiveUpdate(parseJson($response["message"].to(cstring)))
      except CatchableError:
        cwarn "shell: unreadable session message: " & getCurrentExceptionMsg()
      return
  if not externalShellSessionHandler.isNil:
    try:
      discard externalShellSessionHandler(
        id, parseJson($response["message"].to(cstring)))
    except CatchableError:
      cwarn "shell: external session message error: " & getCurrentExceptionMsg()

proc cellMetrics(panel: dom_api.Element): JsObject {.importjs: """
  (function (panel) {
    var rows = panel.querySelector('.shell-rows');
    if (!rows) return {cols: 0, rows: 0};
    var probe = document.createElement('span');
    probe.textContent = 'MMMMMMMMMM';
    probe.style.position = 'absolute';
    probe.style.visibility = 'hidden';
    rows.appendChild(probe);
    var w = probe.getBoundingClientRect().width / 10;
    var h = probe.getBoundingClientRect().height;
    rows.removeChild(probe);
    var row = rows.querySelector('.shell-row');
    if (row) h = row.getBoundingClientRect().height || h;
    if (!w || !h) return {cols: 0, rows: 0};
    return {cols: Math.max(1, Math.floor(rows.clientWidth / w) - 2),
            rows: Math.max(1, Math.floor(rows.clientHeight / h))};
  })(#)""".}
  ## The pane's text area in cells: its width less the two-cell gutter.

proc observeSize(panel: dom_api.Element; cb: proc()): JsObject {.importjs: """
  (function (panel, cb) {
    if (typeof ResizeObserver === 'undefined') return null;
    var ro = new ResizeObserver(function () { cb(); });
    ro.observe(panel);
    return ro;
  })(#, #)""".}

proc disconnectObserver(ro: JsObject) {.importjs:
  "(function (o) { if (o) { o.disconnect(); } })(#)".}
proc shellPanelIn(host: dom_api.Element): dom_api.Element {.importjs:
  "#.querySelector('.isonim-shell')".}
proc later(cb: proc()) {.importjs: "setTimeout(#, 0)".}
proc setPaneId(panel: dom_api.Element; id: cstring) {.importjs:
  "#.setAttribute('data-shell-pane', #)".}

proc fitShell(panel: dom_api.Element; vm: ShellVM) =
  let m = cellMetrics(panel)
  let cols = m["cols"].to(int)
  let rows = m["rows"].to(int)
  if cols <= 0 or rows <= 0:
    return
  if vm.state.val == sssIdle:
    vm.startShell(cols, rows)
  else:
    vm.resizeShell(cols, rows)

proc focusedShellPaneId(): cstring {.importjs: """
  (function () {
    var a = document.activeElement;
    var p = a && a.closest ? a.closest('.isonim-shell') : null;
    return p ? (p.getAttribute('data-shell-pane') || '') : '';
  })()""".}
proc markEventForApp(ev: JsObject) {.importjs: "(#.__ctShellSkip = true)".}

key_router.paneKeyOwner = proc(ev: JsObject): bool =
  ## The focused Shell pane owns every key while its shell runs (§7.5) —
  ## except the one after its prefix, which goes to the router (and is marked
  ## so the pane's own listener leaves it alone).
  let id = focusedShellPaneId()
  if id.len == 0:
    return false
  for (vm, vid) in shellPaneIds:
    if vid == id:
      if vm.state.val != sssRunning:
        return false
      if vm.prefixArmed:
        vm.prefixArmed = false
        vm.note.val = ""
        markEventForApp(ev)
        return false
      return true
  false

setPanelRenderer(Content.Shell,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    let tab = resolveShellTabForHost(host, session)
    let vm = if not tab.isNil: tab.shellVM else: session.shellVM
    renderShellPanel[WebRenderer, dom_api.Element](r, vm))

setPanelDecorator(Content.Shell,
  proc(host: dom_api.Element; session: SessionViewModel) =
    let tab = resolveShellTabForHost(host, session)
    let vm = if not tab.isNil: tab.shellVM else: session.shellVM
    if not tab.isNil and (tab.tabId != 0 or tab.isCtShell):
      wireShellHost(vm, tab.launchSpec, useLaunchSpec = true)
    else:
      wireShellHost(vm)
    let panel = shellPanelIn(host)
    if panel.isNil:
      return
    setPaneId(panel, shellPaneId(vm))
    # Sized once laid out, and again whenever the pane is: the shell starts
    # at the pane's size and follows it (§7.2).
    let ro = observeSize(panel, proc() = fitShell(panel, vm))
    later(proc() = fitShell(panel, vm))
    onCleanup(proc() = disconnectObserver(ro)))

var
  xtermLib {.importc.}: XtermJsLib
  fitAddonLib {.importc.}: XtermFitAddonLib

proc createTerminal(terminal: Terminal, terminalOptions: js): Terminal {.importjs: "new #(#)".}
proc createFitAddon(fitAddon: XtermFitAddon): XtermFitAddon {.importjs: "new #()".}
proc open(terminal: Terminal, node: Node) {.importjs: "#.open(#)".}
proc write(terminal: Terminal, content: cstring) {.importjs: "#.write(#)".}
proc onData(terminal: Terminal, handler: proc(data: cstring): void) {.importcpp: "#.onData(#)".}
proc onKey(terminal: Terminal, handler: proc(event: TerminalIEvent): void) {.importcpp: "#.onKey(#)".}
proc onResize(terminal: Terminal, handler: proc(event: TerminalIEvent): void) {.importcpp: "#.onResize(#)".}
proc onRender(decoration: js, handler: proc) {.importjs: "#.onRender(#)".}
proc onRender(terminal: Terminal, handler: proc(event: RenderEvent): void) {.importjs: "#.onRender(#)".}
proc onScroll(terminal: Terminal, handler: proc(viewportY: int): void) {.importjs: "#.onScroll(#)".}
proc resize(terminal: Terminal, cols: int, rows: int) {.importjs: "#.resize(#,#)".}
proc registerMarker(terminal: Terminal, position: int): js {.importjs: "#.registerMarker(#)".}
proc registerDecoration(terminal: Terminal, decoration: js): js {.importjs: "#.registerDecoration(#)".}
proc loadAddon(terminal: Terminal, addon: TerminalAddon) {.importjs: "#.loadAddon(#)".}
proc fit(addon: XtermFitAddon) {.importjs: "#.fit()".}
proc proposeDimensions(addon: XtermFitAddon): TerminalDimensions {.importjs: "#.proposeDimensions()".}

proc createShellLayoutContainer*(self: ShellComponent) =
  let label = convertComponentLabel(
    Content.Shell, self.data.ui.componentMapping[Content.Shell].len
  )
  let childConfig = GoldenLayoutConfig(
    `type`: cstring"component",
    componentName: cstring"genericUiComponent",
    componentState: GoldenItemState(
      id: self.data.ui.componentMapping[Content.Shell].len,
      label: label,
      content: Content.Shell,
      fullPath: cstring"",
      name: label)
  )

  let resolvedConfig = self.data.ui.contentItemConfig.resolve(childConfig)
  let parent = self.data.ui.layout.groundItem.contentItems[0]
  let index = parent.contentItems.len
  let child = self.data.ui.layout.createAndInitContentItem(resolvedConfig, parent)

  discard parent.addChild(child, index)

proc send(self: ShellComponent, raw: cstring) =
  cwarn "shell: TODO send " & $raw
  self.data.ipc.send "CODETRACER::send-to-shell", ShellEvent(kind: ShellRaw, id: self.id, raw: raw)

proc ensureShellContainer(self: ShellComponent; host: Element): Node =
  ## The `.shell-container` inside `host` (the pane's container), created on
  ## first use. Without a host — the shell-only UI mode, an agent's embedded
  ## terminal — the `shellComponent-<id>` element is looked up, and created
  ## under `#ROOT` when there is none.
  var parent = host
  if parent.isNil:
    let parentContainerId = cstring(&"shellComponent-{self.id}")
    parent = cast[Element](jq(cstring(&"#{parentContainerId}")))
    if parent.isNil:
      let root = cast[Element](jq("#ROOT"))
      parent = document.createElement("div")
      parent.id = parentContainerId
      parent.classList.add(cstring("component-container"))
      root.appendChild(parent)
  var container = cast[Element](parent.querySelector(cstring".shell-container"))
  if container.isNil:
    container = document.createElement("div")
    container.classList.add("shell-container")
    parent.appendChild(container)
  container

proc shellReady(self: ShellComponent): bool =
  ## Defensive helper so callers can check if the xterm instance exists before writing.
  not self.shell.isNil

proc writeShellRaw*(self: ShellComponent, chunk: cstring) =
  ## Write raw data into the shell; drops writes if the terminal is not initialized yet.
  if not self.shellReady():
    cwarn "shell: writeShellRaw dropped because terminal is not initialized"
    return
  self.shell.write(chunk)

proc writeShellLine*(self: ShellComponent, line: cstring) =
  ## Convenience for writing a single line with the proper newline sequence.
  self.writeShellRaw(line & "\r\n")

proc openTrace*(self: ShellComponent, event: SessionEvent) {.exportc.} =
  if event.kind == RecordingCommand:
    self.data.ipc.send "CODETRACER::show-in-debug-instance", js{traceId: event.trace.recordingId, outputLine: -1}

proc showOutputInDebugInstance*(self: ShellComponent, event: SessionEvent, outputLine: int) {.exportc.} =
  if event.kind == RecordingCommand:
    self.data.ipc.send "CODETRACER::show-in-debug-instance", js{traceId: event.trace.recordingId, outputLine: outputLine}

proc determineClickedShellRow(self: ShellComponent, targetNode: Node): int =
  let rowsContainer = cast[Node](jq".xterm-rows")
  let shellRows = rowsContainer.childNodes
  var clickedBufferRow: int = -1

  for index, child in shellRows:
    if targetNode == child:
      clickedBufferRow = index

  let viewportFirstRow = self.shell.buffer.normal.viewportY

  return viewportFirstRow + clickedBufferRow

proc resizeTerminal(terminal: Terminal, fitAddon: XtermFitAddon) =
  clog "shell: resize"
  let proposedDimensions = fitAddon.proposeDimensions()
  terminal.resize(proposedDimensions.cols - 5, proposedDimensions.rows)

proc createShell*(self: ShellComponent; host: Element = nil): Terminal =
  ## Open the shell's terminal in `host`, the pane's container (see
  ## `ensureShellContainer` for no host).
  let container = self.ensureShellContainer(host)
  # create terminal object
  let terminal = createTerminal(
    xtermLib.Terminal,
    js{
      allowProposedApi: true,
      lineHeight: 1,
      fontSize: 14,
      rows: 3,
      cols: 60,
      theme: self.themes["default_dark"],

      scrollback: 0,
      scrollOnUserInput: false
    }
  )

  let shellprompt = "$ "

  terminal.prompt = proc =
    terminal.write("\r\n" & shellprompt)

  terminal.prompt()

  # open xterm terminal
  terminal.open(container)
  self.shell = terminal

  # self.shell.onKey do (e: TerminalIEvent):
  #   self.shell.write(e.key)

  result = terminal

  # # load xterm-addon-fit
  # let fitAddon = createFitAddon(fitAddonLib.FitAddon)

  # terminal.loadAddon(fitAddon)
  # resizeTerminal(terminal, fitAddon)

  # # set resize observer to terminal container
  # let resizeObserver = createResizeObserver(proc(entries: seq[Element]) =
  #   for entry in entries:
  #     resizeTerminal(terminal, fitAddon))

  # resizeObserver.observe(container)

  # terminal.write("Welcome to CodeTracer shell!")

  # add listener to termnal rows
  # let rowsDom = cast[Node](jq(&"#shellComponent-{self.id} .xterm-rows"))

  # try:
  #   rowsDom.addEventListener(cstring"mousedown", proc(ev: Event) =
  #     if ev.target.nodeName == "SPAN":
  #       self.rowIsClicked = true
  #       self.clickedRow = self.determineClickedShellRow(ev.target.parentNode))
  #   rowsDom.addEventListener(cstring"mouseup", proc(ev: Event) =
  #     let target = ev.target
  #     if target.nodeName == "SPAN" and
  #       self.rowIsClicked and
  #       self.clickedRow == self.determineClickedShellRow(ev.target.parentNode):
  #         var lastPreviousEventLine: int = 0
  #         for line, events in self.events:
  #           if line <= self.clickedRow and line > lastPreviousEventLine:
  #             lastPreviousEventLine = line
  #         if lastPreviousEventLine > 0:
  #           let lastRecordEvents = toSeq(self.events[lastPreviousEventLine].items()).filterIt(
  #             it.kind == RecordingCommand)
  #           if lastRecordEvents.len > 0:
  #             let lastRecordEvent = lastRecordEvents[lastRecordEvents.len - 1]
  #             let firstLine = lastRecordEvent.firstLine + self.progressOffset
  #             let lastLine = firstLine + (lastRecordEvent.lastLine - lastRecordEvent.firstLine)
  #             if firstLine <= self.clickedRow and self.clickedRow <= lastLine:
  #               # echo "will open trace with id: ", lastRecordEvent.traceId
  #               self.showOutputInDebugInstance(lastRecordEvents[lastRecordEvents.len - 1], self.clickedRow - lastPreviousEventLine - 4)
  #     self.rowIsClicked = false
  #     self.clickedRow = -1
  #   )
  # except:
  #   cerror "shell: " & getCurrentExceptionMsg()

  # # create gutter
  # let gutter = document.createElement("div")
  # gutter.classList.add("shell-gutter")
  # let scrollableArea = cast[Node](jq(&"#shellComponent-{self.id} .xterm-scroll-area"))
  # scrollableArea.appendChild(gutter)
  # self.gutterDom = gutter

  # self.shell.onRender do (event: RenderEvent):
  #   discard

  # self.shell.onScroll do (viewportY: int):
  #   self.buffer.viewportY = viewportY

  # self.shell.onResize do (event: TerminalIEvent):
  #   discard

  # self.shell.onData do (data: cstring):
  #   self.send(data)

    # clog "shell: key " & $e.key
    # var raw = ""

    # if e.domEvent.keyCode == ENTER_KEY_CODE:
    #   raw = "\n"
    # elif e.domEvent.keyCode == TAB_KEY_CODE:
    #   raw = "\t"
    # elif e.domEvent.keyCode == BACKSPACE_KEY_CODE:
    #   raw = "\b"
    # if raw.len > 0:
    #   self.send(cstring(raw))

proc openShellTab*(data: Data) =
  ## View > Shell: the pane, which the panel host mounts over the tab's
  ## `shellVM` (its decorator starts the shell at the pane's size).
  data.openLayoutTab(Content.Shell)

proc eventSummary(event: SessionEvent): string =
  let explanation = case event.kind:
    of CustomCompilerFlagCommand:
      &"custom compiling flags:     {event.program}"

    of LinkingBinary:
      if event.status == WorkingStatus:
        &"linking binary:             {event.binary}"
      elif event.status == OkStatus:
        &"linked and marked binary:   {event.binary}"
      else:
        &"didn't link binary:         {event.binary}: error {event.errorMessage}"

    of RecordingCommand:
      if event.status == WorkingStatus:
        &"recording command:          {event.command}"
      elif event.status == OkStatus:
        &"recorded command:           trace #{event.trace.recordingId}({event.command})"
      else:
        &"error recording command:    {event.command} error: {event.errorMessage}"

  let time =
    if event.time.toJs.isNil:
      ""
    else:
      $event.time

  &"{explanation} ({event.time})"

proc renderEventStatusView(self: ShellComponent, event: SessionEvent): Node =
  var class = "shell-event-status "

  # style statusDom according to event status
  case event.status:
  of WorkingStatus:
    class = &"{class} working"

  of ErrorStatus:
    class = &"{class} error"

  of OkStatus:
    class = &"{class} done"

  let statusDom = document.createElement("div")
  statusDom.setAttribute(cstring"class", cstring class)
  statusDom

proc renderEventView(self: ShellComponent, event: SessionEvent, eventContainer: kdom.Node) =
  # add event dom
  let eventDom = document.createElement("div")

  eventDom.id = &"shell-event-{event.actionId}"
  eventDom.classList.add("shell-event")

  # add range dom
  let eventRange = document.createElement("div")

  eventRange.classList.add("shell-event-range")

  # add shell summary dom
  let eventSummary = document.createElement("div")

  eventSummary.classList.add("shell-event-summary")
  # `textContent`, not `innerHTML`: `eventSummary` interpolates `event.program`,
  # `event.binary`, `event.command`, `event.errorMessage` and a `recordingId`.
  # A command line, a binary path and a compiler/linker error message are all
  # things a recorded build controls, and none of them is markup.
  eventSummary.textContent = cstring(event.eventSummary())
  eventRange.appendChild(eventSummary)

  let statusDom = self.renderEventStatusView(event)

  # style eventDom according to the event kind
  case event.kind:
  of CustomCompilerFlagCommand:
    eventDom.classList.add("custom-compiler-flag-command")

  of LinkingBinary:
    eventDom.classList.add("linking-binary")

  of RecordingCommand:
    eventDom.classList.add("recording-command")

  eventDom.appendChild(eventRange)
  eventDom.appendChild(statusDom)

  # eventDom.appendChild(typeDom)
  eventContainer.appendChild(eventDom)

  # add reference to event dom
  self.eventsDoms[event.actionId] = eventDom

proc updateEventStatus(self: ShellComponent, event: SessionEvent) =
  let eventDom = self.eventsDoms[event.actionId]
  discard jsDelete(eventDom.findNodeInElement("shell-event-status"))

  let newStatusDom = self.renderEventStatusView(event)
  eventDom.appendChild(newStatusDom)


method onUpdatedShell*(self: ShellComponent, response: ShellUpdate) {.async.} =
  clog "shell: onUpdatedShell: " & $response.kind
  case response.kind:
  of ShellUpdateRaw:
    self.shell.write(response.raw)

  of ShellEvents:
    if self.progressOffset == 0:
      let localProgress =
        self.shell.buffer.normal.length -
        self.shell.rows +
        self.shell.buffer.normal.cursorY
      self.progressOffset = localProgress - response.progress
    for event in response.events:
      let firstLine = event.firstLine + self.progressOffset
      if not self.eventContainers.hasKey(firstLine):
        let newContainer = document.createElement("div")
        newContainer.id = &"shell-events-{firstLine}"
        newContainer.classList.add("shell-events")
        newContainer.style.top = &"{firstLine * self.lineHeight}px"
        self.gutterDom.appendChild(newContainer)
        self.eventContainers[firstLine] = newContainer
      let eventContainer = self.eventContainers[firstLine]
      eventContainer.style.height =
        &"{(event.lastLine - event.firstLine) * self.lineHeight}px"
      if not self.events.hasKey(firstLine):
        self.events[firstLine] = JsAssoc[int, SessionEvent]{}
      var lineEvents = self.events[firstLine]
      if not lineEvents.hasKey(event.actionId) and
        not self.eventsDoms.hasKey(event.actionId):
        lineEvents[event.actionId] = event
        self.renderEventView(event, eventContainer)
      elif lineEvents[event.actionId].status != event.status:
        await wait(2_000)
        lineEvents[event.actionId] = event
        self.updateEventStatus(event)
      else:
        continue
