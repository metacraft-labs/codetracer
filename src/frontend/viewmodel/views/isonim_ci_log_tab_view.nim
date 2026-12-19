## views/isonim_ci_log_tab_view.nim
##
## Read-only virtual-file CI log tab rendered inside the main editor area
## (`CIP-AREQ4`). Drives directly off `EditorVM`'s `VirtualFileTab` state so
## search, line numbers, ANSI/log highlighting, jump-to-error, live tailing,
## and direct Jump-to-Trace work identically across MockRenderer and WebRenderer.

import std/[options, strutils]

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/[editor_vm, virtual_file_model]

export signals, computation, components

proc findTabByUri(vm: EditorVM; uri: string): Option[VirtualFileTab] =
  for t in vm.virtualFiles.val:
    if t.uri == uri:
      return some(t)
  none(VirtualFileTab)

proc renderLogSpan[R, N](r: R; sp: VirtualLogSpan): N =
  var cls = "ci-log-span"
  if sp.fgToken.len > 0:
    cls.add(" " & sp.fgToken)
  if sp.bold: cls.add(" ci-ansi-bold")
  if sp.dim: cls.add(" ci-ansi-dim")
  if sp.italic: cls.add(" ci-ansi-italic")
  if sp.underline: cls.add(" ci-ansi-underline")
  ui(r):
    span(class = cls):
      text sp.text

proc renderCiLogTab*[R, N](r: R; vm: EditorVM; uri: string): N =
  ## Renders a read-only CI log virtual file (`ct-ci://...`) inside the main
  ## editor area with line numbers, ANSI highlighting, search, jump-to-error,
  ## live tail toggle, and Open Trace button.
  mixin clearChildren, appendChild, setAttribute, createTextNode

  var headerInfoNode, controlsHost, linesHost: N

  let root = ui(r):
    tdiv(class = "ci-virtual-log-tab"):
      tdiv(class = "ci-virtual-log-toolbar"):
        tdiv(ref = headerInfoNode, class = "ci-virtual-log-meta"):
          discard
        tdiv(ref = controlsHost, class = "ci-virtual-log-controls"):
          discard
      tdiv(ref = linesHost, class = "ci-virtual-log-lines ci-mono"):
        discard

  r.setAttribute(root, "data-ct-virtual-uri", uri)
  r.setAttribute(root, "data-ct-readonly", "true")

  createEffect proc() =
    let tabOpt = findTabByUri(vm, uri)
    r.clearChildren(headerInfoNode)
    r.clearChildren(controlsHost)
    r.clearChildren(linesHost)
    if tabOpt.isNone:
      let missing = ui(r):
        tdiv(class = "ci-empty-state"):
          text "Virtual log closed."
      r.appendChild(linesHost, missing)
      return

    let tab = tabOpt.get()
    let meta = ui(r):
      tdiv(class = "ci-virtual-log-meta-inner"):
        span(class = "ci-pill-ro"):
          text "READ-ONLY"
        if tab.isLiveStreaming:
          span(class = "ci-live-indicator"):
            text "LIVE"
        span(class = "ci-virtual-log-uri ci-mono"):
          text tab.uri
        if tab.subtitle.len > 0:
          span(class = "ci-virtual-log-subtitle"):
            text tab.subtitle
    r.appendChild(headerInfoNode, meta)

    let matchCountText =
      if tab.searchQuery.len == 0: ""
      elif tab.searchMatches.len == 0: "0 matches"
      else: $(tab.activeMatchIdx + 1) & "/" & $tab.searchMatches.len

    let errCount = tab.errorLineIndices.len
    let controls = ui(r):
      tdiv(class = "ci-virtual-log-controls-inner"):
        if tab.searchQuery.len > 0:
          span(class = "ci-search-badge"):
            text ("Find: " & tab.searchQuery & " (" & matchCountText & ")")
          button(class = "ci-action-btn",
                 onclick = proc() = discard vm.prevVirtualSearchMatch(uri)):
            text "↑"
          button(class = "ci-action-btn",
                 onclick = proc() = discard vm.nextVirtualSearchMatch(uri)):
            text "↓"
        if errCount > 0:
          button(class = "ci-action-btn ci-error-jump-btn",
                 onclick = proc() = discard vm.jumpToNextVirtualError(uri)):
            text ("Errors (" & $errCount & ") ↓")
        button(class = (if tab.autoTail: "ci-action-btn active" else: "ci-action-btn"),
               onclick = proc() = vm.toggleVirtualAutoTail(uri)):
          text (if tab.autoTail: "Auto-tail ✓" else: "Auto-tail")
        if tab.traceId.isSome and tab.traceId.get().len > 0:
          button(class = "ci-action-btn ci-open-trace-btn",
                 onclick = proc() = discard vm.openTraceFromVirtualFile(uri)):
            text "Open Trace ▶"
    r.appendChild(controlsHost, controls)

    let activeMatchLineIdx =
      if tab.activeMatchIdx >= 0 and tab.activeMatchIdx < tab.searchMatches.len:
        tab.searchMatches[tab.activeMatchIdx]
      else: -1

    for idx, line in tab.lines:
      var lineCls = "ci-log-line"
      if line.stream == vlsStderr or line.isError:
        lineCls.add(" ci-log-line--error")
      if idx == activeMatchLineIdx:
        lineCls.add(" ci-log-line--active-match")
      elif idx in tab.searchMatches:
        lineCls.add(" ci-log-line--match")

      var contentNode: N
      let rowNode = ui(r):
        tdiv(class = lineCls):
          span(class = "ci-log-lineno"):
            text $line.lineNumber
          if line.pid.isSome:
            span(class = "ci-log-pid"):
              text ("[" & $line.pid.get() & "]")
          span(ref = contentNode, class = "ci-log-text"):
            discard
      r.setAttribute(rowNode, "data-ct-line", $line.lineNumber)
      for sp in line.spans:
        r.appendChild(contentNode, renderLogSpan[R, N](r, sp))
      r.appendChild(linesHost, rowNode)

  root
