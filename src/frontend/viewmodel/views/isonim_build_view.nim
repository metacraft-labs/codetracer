## views/isonim_build_view.nim
##
## IsoNim DOM-rendering view for the Build panel (the desktop's BUILD pane).
##
## Renders a live, reactive DOM tree driven by ``BuildVM`` signals, under any
## renderer (Shared-DOM-Front-Ends D3): the browser's on the desktop, the Mock
## renderer in the headless suites.
##
## D-71 (UI-Design-Decisions.md; Figma: CodeTracer Design System, page "BUILD
## redesign", 5914:2 failed and 5918:69 while building): "say the result first,
## fold what passed, open what broke". The structure (the Playwright contract
## in ``src/tests/gui/page-objects/panes/build/build-pane.ts``):
##
##   div.build-panel[data-empty="true" while there is no build]
##     div.build-header[.build-failed | .build-succeeded | .build-cancelled]
##       div.build-verdict
##         span.build-verdict-icon.build-icon--{state}
##         div.build-command-label                      "Build failed"
##         div.build-verdict-counts
##           span.build-verdict-part[.--error|.--warning|.build-duration]
##       div.build-header-controls
##         button.build-history-btn[.active]  "History"  click→the menu
##         button.build-task-picker            task      click→pickTask
##         button.build-jump-btn   (failed)    primary   click→jumpToFirstError
##         button.build-ctrl-btn.build-run-btn            click→runBuild
##         button.build-ctrl-btn.build-stop-btn[.disabled] (running) click→cancelBuild
##         button.build-ctrl-btn.build-clear-btn          click→clearOutput
##     div.build-progress > div.build-progress-done   (running, `[n/m]` known)
##     div.build-history-menu (shown while open)
##       div.build-history-item[.active]                click→showBuild
##     div.build-empty
##     div#build.build-output-container
##       WITH STEPS (`buildSteps`, the log's `[n/m]` / `::group::` headers):
##       div.build-step.build-step--{state}[.open]
##         div.build-step-row  (role=button, aria-expanded)  click→toggleFold
##           span.build-step-chevron  span.build-icon--{state}
##           span.build-step-title  span.build-step-detail  span.build-step-time
##         div.build-step-log  (open)  → the step's lines
##       div.build-step.build-warnings-group  (all warnings, folded)
##       WITHOUT STEPS: the lines, one log, as before D-71.
##       A LINE: div.build-output-line.build-clickable.build-line-{severity}
##                 (an error or warning: icon, file:line link, message)
##               OR div.build-stdout / div.build-stderr (styled runs)
##               data-line = its number in the log (the gutter, CSS)
##
## PLAT-56 (Build-Output-Pane.md §3.13): every word is the ViewModel's
## (`build_output_model`). A plain line is drawn from its STYLED RUNS — one
## `<span>` per run, styled with `terminal_output_model.cssOf` — so the text
## is a text node (no markup a compiler printed can be injected). A located
## error or warning line is drawn as its icon, its location (the link) and its
## message (`diagnosticParts`); the line as the compiler wrote it is the row's
## tooltip.

when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation

import std/strutils
import isonim/core/[signals, computation, batch]
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
import isonim/dsl/[ui, components]

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../store/types
import ../viewmodels/build_vm
import ../viewmodels/terminal_output_model

# The generic view expands the DSL where it is instantiated.
export signals, computation, components

# ---------------------------------------------------------------------------
# Reactive helpers
# ---------------------------------------------------------------------------

proc displayIf(cond: bool): string =
  if cond: "inline-block" else: "none"

proc flexIf(cond: bool): string =
  if cond: "inline-flex" else: "none"

proc headerClass*(status: BuildStatus): string =
  ## ``build-header`` plus the verdict's modifier (the CSS hooks
  ## ``.build-header.build-failed`` / ``.build-succeeded``; PLAT-56 adds
  ## ``.build-cancelled``, D-71 ``.build-in-progress`` — not
  ## ``.build-running``, which is the status bar's indicator, styled globally).
  case status
  of bsFailed: "build-header build-failed"
  of bsSucceeded: "build-header build-succeeded"
  of bsCancelled: "build-header build-cancelled"
  of bsRunning: "build-header build-in-progress"
  of bsIdle: "build-header"

proc verdictIconClass(status: BuildStatus): string =
  ## The status icon before the verdict (the design system's alert-icons).
  case status
  of bsFailed: "build-verdict-icon build-icon--error"
  of bsSucceeded: "build-verdict-icon build-icon--success"
  of bsCancelled: "build-verdict-icon build-icon--warning"
  of bsRunning: "build-verdict-icon build-icon--info"
  of bsIdle: "build-verdict-icon build-icon--none"

proc stateWord(st: BuildStepState): string =
  case st
  of bssPassed: "passed"
  of bssWarned: "warned"
  of bssFailed: "failed"
  of bssRunning: "running"
  of bssStopped: "stopped"
  of bssWaiting: "waiting"
  of bssSkipped: "skipped"

proc stepIconClass(st: BuildStep): string =
  ## The step's status icon; the opening lines and steps not reached have
  ## none (an empty slot, so the titles line up).
  if st.header < 0 and st.number == 0:
    return "build-step-icon build-icon--none"
  case st.state
  of bssPassed: "build-step-icon build-icon--success"
  of bssWarned: "build-step-icon build-icon--warning"
  of bssFailed: "build-step-icon build-icon--error"
  of bssRunning: "build-step-icon build-icon--info"
  of bssStopped: "build-step-icon build-icon--warning"
  of bssWaiting, bssSkipped: "build-step-icon build-icon--none"

proc stopButtonClass(vm: BuildVM): string =
  if vm.isRunning.val:
    "build-ctrl-btn build-stop-btn ct-button-md-secondary"
  else:
    "build-ctrl-btn build-stop-btn ct-button-md-secondary disabled"

proc isDiagnostic(line: BuildOutputLine): bool =
  line.located and line.severity in {blsError, blsWarning}

proc lineClass*(line: BuildOutputLine): string =
  ## CSS class for a single output line. A line with a location is a jump
  ## target (``build-clickable``) coloured by its severity; any other line by
  ## its stream (``build-stdout`` / ``build-stderr``).
  if line.located:
    let severity = case line.severity
                   of blsError:   "build-line-error"
                   of blsWarning: "build-line-warning"
                   of blsInfo:    "build-line-info"
                   of blsNone:    ""
    if severity.len > 0:
      "build-output-line build-clickable " & severity
    else:
      "build-output-line build-clickable"
  elif line.isStdout:
    "build-stdout"
  else:
    "build-stderr"

proc lineJumpHandler(vm: BuildVM; line: BuildOutputLine): proc() =
  ## The click handler of one output row: open the location `line` names.
  ##
  ## A FACTORY, because the rows are built in a `for` loop and Nim closures
  ## capture by reference: a `let` in the loop body (or the loop variable) is
  ## ONE variable for the whole loop, so an inline `proc() = vm.jumpToLine(x)`
  ## made every row open the LAST row's location (codetracer#860 sweep;
  ## https://nim-lang.org/docs/manual.html#procedures-closures). `line` is
  ## this call's own parameter, so each row's closure owns its value.
  result = proc() = vm.jumpToLine(line)

proc historyPick(vm: BuildVM; index: int; open: Signal[bool]): proc() =
  ## A history entry's click (a factory for `lineJumpHandler`'s reason):
  ## -1 the current build, else history entry `index`.
  result = proc() =
    vm.showBuild(index)
    open.val = false

proc foldToggle(vm: BuildVM; key: string; byItself: bool): proc() =
  ## A step row's click (a factory for `lineJumpHandler`'s reason).
  result = proc() = vm.toggleFold(key, byItself)

proc el[R](r: R; tag, class: string): auto =
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild, addEventListener, clearChildren
  result = r.createElement(tag)
  if class.len > 0:
    r.setAttribute(result, "class", class)

proc textEl[R](r: R; tag, class, text: string): auto =
  mixin createElement, createTextNode, setAttribute, appendChild
  result = el(r, tag, class)
  r.appendChild(result, r.createTextNode(text))

proc actionButton[R](r: R; class, label, title: string;
                     action: proc()): auto =
  ## A labelled button of the verdict bar (D-71: words, not icons). One
  ## builder for all four, so they look and answer alike.
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener
  result = textEl(r, "button", class, label)
  r.setAttribute(result, "type", "button")
  if title.len > 0:
    r.setAttribute(result, "title", title)
  r.addEventListener(result, "click", action)

proc lineNodeOf[R](r: R; vm: BuildVM; line: BuildOutputLine;
                   index: int): auto =
  ## One output line: its class, its number (the gutter), its content, its
  ## click. An error or warning with a location is its icon, its location as
  ## a link and its message; any other line its styled runs.
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild, addEventListener, clearChildren
  result = el(r, "div", lineClass(line))
  r.setAttribute(result, "data-line", $(index + 1))
  if line.located:
    r.setAttribute(result, "role", "button")
    r.setAttribute(result, "tabindex", "0")
  if line.isDiagnostic:
    let parts = diagnosticParts(line)
    r.setAttribute(result, "title", line.text)
    r.appendChild(result, el(r, "span", "build-line-icon"))
    if parts.before.len > 0:
      r.appendChild(result, textEl(r, "span", "build-line-before",
                                   parts.before & " "))
    r.appendChild(result, textEl(r, "span", "build-line-link", parts.location))
    if parts.message.len > 0:
      r.appendChild(result, textEl(r, "span", "build-line-message",
                                   parts.message))
  else:
    for run in line.runs:
      let span = r.createElement("span")
      let css = cssOf(run.style)
      if css.len > 0:
        r.setAttribute(span, "style", css)
      # D-79: the run's palette class, which the light theme repaints
      # (`ansi_palette.styl`); the dark themes keep the inline colour.
      let ansi = ansiClassOf(run.style)
      if ansi.len > 0:
        r.setAttribute(span, "class", ansi)
      r.appendChild(span, r.createTextNode(run.text))
      r.appendChild(result, span)
  if line.located:
    r.addEventListener(result, "click", lineJumpHandler(vm, line))

proc foldRowOf[R](r: R; vm: BuildVM; key, iconClass, title, detail,
                  time: string; open, byItself, inert: bool): auto =
  ## A row that folds: a step, or the warnings row — and its time's node, for
  ## a running step's clock. `inert` (a step not reached) has nothing to show
  ## and takes no click.
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener
  let row = el(r, "div", "build-step-row")
  result = (row: row, time: textEl(r, "span", "build-step-time", time))
  if not inert:
    r.setAttribute(row, "role", "button")
    r.setAttribute(row, "tabindex", "0")
    r.setAttribute(row, "aria-expanded", (if open: "true" else: "false"))
    r.setAttribute(row, "title", BuildStepFoldTitles[ord(open)])
  r.appendChild(row, el(r, "span", "build-step-chevron" &
                                   (if open: " open" else: "")))
  r.appendChild(row, el(r, "span", iconClass))
  r.appendChild(row, textEl(r, "span", "build-step-title", title))
  if detail.len > 0:
    r.appendChild(row, textEl(r, "span", "build-step-detail", detail))
  r.appendChild(row, el(r, "span", "build-step-spacer"))
  r.appendChild(row, result.time)
  if not inert:
    r.addEventListener(row, "click", foldToggle(vm, key, byItself))

when defined(js):
  import std/jsffi
  import ./list_scrubber_dom

  proc buildSetTimeout(fn: proc(); ms: int) {.importjs: "setTimeout(#, #)".}
  proc scrollToBottom(node: JsObject) {.importjs:
    "(function(node) { if (node) { node.scrollTop = node.scrollHeight; } })(#)".}
  proc scrollFirstFailedIntoView(node: JsObject) {.importjs:
    "(function(n){const s=n&&n.querySelector('.build-step--failed');" &
    "if(s){n.scrollTop=Math.max(0,s.offsetTop-n.offsetTop);}})(#)".}
  proc outputContainerOf(panel: JsObject): JsObject {.importjs:
    "(#.querySelector('.build-output-container') || null)".}
  proc firstBuildLineHeight(el: JsObject): float {.importjs:
    "(function(e){const l=e.querySelector('[data-line]');return l ? l.getBoundingClientRect().height : 0;})(#)".}

proc renderBuildPanel*[R, N](r: R; vm: BuildVM): N =
  ## The build panel, under any renderer (Shared-DOM-Front-Ends D3), mounted
  ## on the desktop by `ui/panel_host`.
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild, addEventListener, clearChildren
  let historyOpen = createSignal(false)
  let panel = el(r, "div", "build-panel isonim-build")

  # The verdict bar: the result in words and counts, then the actions.
  let header = el(r, "div", "build-header")
  let verdict = el(r, "div", "build-verdict")
  let verdictIcon = el(r, "span", "build-verdict-icon build-icon--none")
  r.appendChild(verdict, verdictIcon)
  let label = el(r, "div", "build-command-label")
  r.appendChild(verdict, label)
  let counts = el(r, "div", "build-verdict-counts")
  r.appendChild(verdict, counts)
  r.appendChild(header, verdict)
  let controls = el(r, "div", "build-header-controls")
  let historyBtn = textEl(r, "button", "build-history-btn ct-button-md-secondary",
                          BuildHistoryLabel)
  r.setAttribute(historyBtn, "type", "button")
  r.setAttribute(historyBtn, "title", "Show the build history")
  r.addEventListener(historyBtn, "click", proc() =
    historyOpen.val = not historyOpen.val)
  r.appendChild(controls, historyBtn)
  let taskPicker = el(r, "button", "build-task-picker ct-button-md-secondary")
  r.setAttribute(taskPicker, "type", "button")
  r.setAttribute(taskPicker, "title", BuildTaskPickerTitle)
  let taskLabel = el(r, "span", "build-task-label")
  r.appendChild(taskPicker, taskLabel)
  r.appendChild(taskPicker, el(r, "span", "build-task-chevron"))
  r.addEventListener(taskPicker, "click", proc() =
    if not vm.pickTask.isNil: vm.pickTask())
  r.appendChild(controls, taskPicker)
  let jumpBtn = actionButton(r, "build-jump-btn ct-button-md-secondary",
                             BuildJumpToFirstErrorLabel, "", proc() =
    vm.jumpToFirstError())
  r.appendChild(controls, jumpBtn)
  let runBtn = actionButton(r, "build-ctrl-btn build-run-btn ct-button-md-secondary",
                            BuildRerunLabel, BuildControlTitles[0], proc() =
    if not vm.runBuild.isNil: vm.runBuild())
  r.appendChild(controls, runBtn)
  let stopBtn = actionButton(r, stopButtonClass(vm), BuildStopLabel,
                             BuildControlTitles[1], proc() =
    if vm.isRunning.val: vm.cancelBuild())
  r.appendChild(controls, stopBtn)
  let clearBtn = actionButton(r, "build-ctrl-btn build-clear-btn ct-button-md-secondary",
                              BuildClearLabel, BuildControlTitles[2], proc() =
    vm.clearOutput())
  r.appendChild(controls, clearBtn)
  r.appendChild(header, controls)
  r.appendChild(panel, header)
  # Under the verdict while a build runs: how far it is (`[n/m]`).
  let progress = el(r, "div", "build-progress")
  let progressDone = el(r, "div", "build-progress-done")
  r.appendChild(progress, progressDone)
  r.appendChild(panel, progress)
  let menu = el(r, "div", "build-history-menu")
  r.appendChild(panel, menu)
  let empty = el(r, "div", "build-empty")
  r.appendChild(empty, r.createTextNode(BuildIdleText))
  r.appendChild(panel, empty)
  let output = el(r, "div", "build-output-container")
  r.setAttribute(output, "id", "build")
  r.appendChild(panel, output)

  # The verdict bar: the verdict, the counts, which actions show. Redrawn
  # when the build changes, not on the clock's ticks: the clock effect below
  # moves only the running build's time (`liveDuration`).
  var liveDuration: N
  var liveBuildStart = 0.0
  var hasLiveDuration = false
  createRenderEffect proc() =
    let shown = vm.shownSnapshot()
    let st = shown.status
    let nowMs = untrack(proc(): float = vm.clockMs.val)
    hasLiveDuration = false
    r.setAttribute(header, "class", headerClass(st))
    r.setAttribute(verdictIcon, "class", verdictIconClass(st))
    r.clearChildren(label)
    r.appendChild(label, r.createTextNode(shown.verdictTitle))
    r.clearChildren(counts)
    for part in shown.verdictParts(nowMs):
      let isTime = part.tone == bvtPlain and part.text.endsWith(" s")
      let cls =
        case part.tone
        of bvtError: "build-verdict-part build-verdict-part--error"
        of bvtWarning: "build-verdict-part build-verdict-part--warning"
        of bvtPlain:
          if isTime: "build-verdict-part build-duration"
          else: "build-verdict-part"
      let node = textEl(r, "span", cls, part.text)
      r.appendChild(counts, node)
      if isTime and st == bsRunning:
        liveDuration = node
        liveBuildStart = shown.startMs
        hasLiveDuration = true
    let running = st == bsRunning
    r.setStyle(taskPicker, "display",
               flexIf(st != bsIdle and not vm.pickTask.isNil))
    r.clearChildren(taskLabel)
    r.appendChild(taskLabel, r.createTextNode(shown.taskLabel))
    r.setStyle(jumpBtn, "display",
               flexIf(st == bsFailed and shown.firstErrorLine >= 0))
    r.setStyle(runBtn, "display", flexIf(not running))
    r.clearChildren(runBtn)
    r.appendChild(runBtn, r.createTextNode(
      if st == bsIdle: "Run build" else: BuildRerunLabel))
    r.setAttribute(stopBtn, "class", stopButtonClass(vm))
    r.setStyle(stopBtn, "display", flexIf(running))
    r.setStyle(clearBtn, "display", flexIf(st != bsIdle and not running))
    let hasHistory = vm.history.val.len > 0
    r.setStyle(historyBtn, "display", flexIf(hasHistory))
    r.setAttribute(historyBtn, "class",
                   "build-history-btn ct-button-md-secondary" &
                   (if not vm.showingLatest: " active" else: ""))
    let p = shown.buildProgress
    r.setStyle(progress, "display", (if p >= 0.0: "block" else: "none"))
    r.setStyle(progressDone, "transform",
               "scaleX(" & formatFloat(max(0.0, p), ffDecimal, 3) & ")")

  # The history picker: the current build, then the history, newest first.
  createRenderEffect proc() =
    let open = historyOpen.val and vm.history.val.len > 0
    let labels = vm.historyLabels()
    let shownAt = (if vm.showingLatest: 0 else: vm.shownIndex.val + 1)
    r.setStyle(menu, "display", if open: "block" else: "none")
    # The verdict bar drops its bottom line while the list is open: the list
    # is told apart by its darker fill instead (D-71).
    r.setAttribute(header, "data-history", if open: "open" else: "")
    r.clearChildren(menu)
    for i, text in labels:
      let item = el(r, "div", "build-history-item" &
                              (if i == shownAt: " active" else: ""))
      r.setAttribute(item, "role", "menuitem")
      r.appendChild(item, r.createTextNode(text))
      r.addEventListener(item, "click", historyPick(vm, i - 1, historyOpen))
      r.appendChild(menu, item)

  # The running build's time and its running step's time, ticked by the
  # build's clock without redrawing the verdict bar or the log (D-71; those
  # are rebuilt only when the build's lines or the folds change).
  var liveTime: N
  var liveStart = 0.0
  var hasLive = false
  createRenderEffect proc() =
    let now = vm.clockMs.val
    if hasLiveDuration and liveBuildStart > 0.0:
      r.clearChildren(liveDuration)
      r.appendChild(liveDuration, r.createTextNode(
        formatPaneDuration(max(0.0, now - liveBuildStart))))
    if hasLive and liveStart > 0.0:
      r.clearChildren(liveTime)
      r.appendChild(liveTime, r.createTextNode(
        formatPaneDuration(max(0.0, now - liveStart))))

  # The output: the shown build's steps (or its one log), rebuilt when its
  # lines or the folds change; with no build, the empty state.
  var scrolledFailure = 0
  createRenderEffect proc() =
    let shown = vm.shownSnapshot()
    discard vm.folds.val
    let idle = shown.status == bsIdle and shown.output.len == 0
    r.setStyle(empty, "display", (if idle: "block" else: "none"))
    # The stylesheet keys the empty layout on this, not on the inline
    # `display` (css-has-invalidation).
    r.setAttribute(panel, "data-empty", if idle: "true" else: "false")
    r.clearChildren(output)
    hasLive = false
    let steps = shown.buildSteps
    if steps.len == 0:
      for i, line in shown.output:
        r.appendChild(output, lineNodeOf(r, vm, line, i))
    else:
      let nowMs = untrack(proc(): float = vm.clockMs.val)
      for k, st in steps:
        let key = shown.stepKey(k)
        let byItself = st.stepOpensByItself
        let inert = st.state in {bssWaiting, bssSkipped}
        let open = not inert and vm.isOpen(key, byItself)
        let box = el(r, "div", "build-step build-step--" & stateWord(st.state) &
                               (if open: " open" else: ""))
        let ms = st.stepDurationMs(nowMs)
        let row = foldRowOf(r, vm, key, stepIconClass(st), st.title,
                            st.stepDetailText,
                            (if ms >= 0.0: formatPaneDuration(ms) else: ""),
                            open, byItself, inert)
        r.appendChild(box, row.row)
        if st.state == bssRunning:
          liveTime = row.time
          liveStart = st.startMs
          hasLive = true
        if open:
          let log = el(r, "div", "build-step-log")
          for i in st.first ..< st.last:
            r.appendChild(log, lineNodeOf(r, vm, shown.output[i], i))
          r.appendChild(box, log)
        r.appendChild(output, box)
      # Every warning, gathered in one folded row at the end.
      let warnings = shown.warningLines
      if warnings.len > 0:
        let key = shown.warningsKey
        let open = vm.isOpen(key, false)
        let box = el(r, "div", "build-step build-warnings-group" &
                               (if open: " open" else: ""))
        r.appendChild(box, foldRowOf(r, vm, key,
          "build-step-icon build-icon--warning",
          warningsRowTitle(warnings.len),
          warningsRowDetail(shown.warningFileCount), "", open, false,
          false).row)
        if open:
          let log = el(r, "div", "build-step-log")
          for i in warnings:
            r.appendChild(log, lineNodeOf(r, vm, shown.output[i], i))
          r.appendChild(box, log)
        r.appendChild(output, box)
    when defined(js):
      when N is isonim_dom.Element:
        if shown.latest and shown.status == bsRunning and vm.autoScroll.val:
          scrollToBottom(cast[JsObject](output))
        elif shown.status == bsFailed and steps.len > 0 and
             scrolledFailure != shown.number:
          # A failed build: its first failed step in view, once.
          scrolledFailure = shown.number
          scrollFirstFailedIntoView(cast[JsObject](output))

  when defined(js):
    when N is isonim_dom.Element:
      # Attached once the panel is in the document: the output's scrollbar
      # is the shared list scrubber (PLAT-51, Scrollbar-Scrubbers.md §2; the
      # same model the terminal and GPUI draw), and its horizontal bar the
      # shared one (PLAT-70, Horizontal-Overflow.md §4).
      let panelEl = panel
      buildSetTimeout(proc() =
        let p = cast[JsObject](panelEl)
        let container = outputContainerOf(p)
        if not container.isNil:
          proc lineHeight(): float =
            let h = firstBuildLineHeight(container)
            if h > 0.0: h else: 24.0
          discard attachListScrubber(container, p,
            total = proc(): int = vm.shownSnapshot().output.len,
            current = proc(): int = -1,
            rowHeight = lineHeight,
            paneId = "buildOutput")
          discard attachHorizontalScrubber(container, p,
                                           paneId = "buildOutput",
                                           verticalTrack = true)
      , 0)

  panel
