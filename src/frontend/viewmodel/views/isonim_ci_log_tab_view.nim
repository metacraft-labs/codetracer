## views/isonim_ci_log_tab_view.nim
##
## Read-only virtual-file CI log tab rendered inside the main editor area
## (`CIP-AREQ4`). Drives directly off `EditorVM`'s `VirtualFileTab` state so
## search, line numbers, ANSI/log highlighting, jump-to-error, live tailing,
## and direct Jump-to-Trace work identically across MockRenderer and WebRenderer.
##
## The lines scroll on two things only. A press that asks for a line — Next
## error, a search step or a new search query — brings that line's row into
## view, even when the cursor was already on it: the press bumps the tab's
## `revealSerial`. And while Follow output is on (when the tab is drawn,
## turned on, or re-filled) the lines are scrolled to their end. Nothing else
## moves them: not other writes to `EditorVM.cursorLine` (an agent's or a
## collaborator's cursor), not a refill with Follow output off, which keeps
## the reader's scroll position. `ciLogScrollTarget` decides; the browser
## arm sets the lines' `scrollTop` from the row's `offsetTop` (the lines are
## the rows' offset parent, `.ci-virtual-log-lines`), so no ancestor scrolls.
##
## The first draw happens before the panel host appends the tab to the
## document (`ui/ci_panel`'s `Content.CiLog` renderer returns the node), and
## a detached element keeps no `scrollTop`. A scroll asked for while the
## lines are detached therefore waits, frame by frame, until they are in the
## document, as `ui/unified_diff.initEditorWhenAttached` waits for its host.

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

type
  CiLogScrollState = object
    ## What the lines were last drawn for.
    drawn: bool
    count: int
    autoTail: bool
    reveal: int
      ## The tab's `revealSerial` last answered.

const CiLogScrollToEnd = -1
  ## `ciLogScrollTarget`'s answer for Follow output: the lines' end.

const CiLogAttachFrameLimit = 120
  ## About two seconds of frames, `ui/unified_diff`'s `EditorAttachFrameLimit`:
  ## lines still detached after this are not going to be shown, and their
  ## scroll is dropped.

proc ciLogScrollTarget(s: var CiLogScrollState; tab: VirtualFileTab): int =
  ## Where the lines are scrolled after a draw: the line a press asked for
  ## (`revealSerial` moved since the last draw); `CiLogScrollToEnd` when
  ## Follow output is on and the tab was first drawn, it was turned on, or
  ## the lines changed; else 0, the scroll position kept.
  let last = if tab.lines.len > 0: tab.lines[^1].lineNumber else: 0
  if s.drawn and tab.revealSerial != s.reveal and
     tab.revealLine > 0 and tab.revealLine <= last:
    result = tab.revealLine
  elif tab.autoTail and last > 0 and
       (not s.drawn or not s.autoTail or tab.lines.len != s.count):
    result = CiLogScrollToEnd
  s = CiLogScrollState(drawn: true, count: tab.lines.len,
                       autoTail: tab.autoTail, reveal: tab.revealSerial)

when defined(js):
  proc ciLogScrollTopOf(el: isonim_dom.Element): float
    {.importjs: "(#.scrollTop || 0)".}
  proc ciLogSetScrollTop(el: isonim_dom.Element; v: float)
    {.importjs: "#.scrollTop = #".}
  proc ciLogScrollToEnd(host: isonim_dom.Element)
    {.importjs: "((h) => { h.scrollTop = h.scrollHeight; })(#)".}
  proc ciLogRevealLine(host: isonim_dom.Element; line: cstring)
    {.importjs: """((h, l) => {
      var row = h.querySelector('.ci-log-line[data-ct-line="' + l + '"]');
      if (!row) return;
      var top = row.offsetTop, bottom = top + row.offsetHeight;
      if (top < h.scrollTop) h.scrollTop = top;
      else if (bottom > h.scrollTop + h.clientHeight)
        h.scrollTop = bottom - h.clientHeight;
    })(#, #)""".}
  proc ciLogIsConnected(el: isonim_dom.Element): bool
    {.importjs: "Boolean(#.isConnected)".}
  proc ciLogNextFrame(f: proc()) {.importjs: "requestAnimationFrame(#)".}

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
  var scroll: CiLogScrollState

  when defined(js):
    when N is isonim_dom.Element:
      var pending = 0
        ## A scroll asked for while the lines were detached, not yet made.
      var waiting = false
        ## A frame is booked to make `pending` once the lines are attached.

      proc scrollLines(target: int; savedTop: float) =
        if target == CiLogScrollToEnd:
          ciLogScrollToEnd(linesHost)
        elif target > 0:
          if savedTop >= 0 and ciLogScrollTopOf(linesHost) != savedTop:
            ciLogSetScrollTop(linesHost, savedTop)
          ciLogRevealLine(linesHost, cstring($target))
        elif savedTop >= 0 and ciLogScrollTopOf(linesHost) != savedTop:
          ciLogSetScrollTop(linesHost, savedTop)

      proc scrollOnceAttached(frame: int) =
        waiting = false
        if pending == 0:
          return
        if ciLogIsConnected(linesHost):
          let target = pending
          pending = 0
          scrollLines(target, -1.0)
        elif frame >= CiLogAttachFrameLimit:
          pending = 0
        else:
          waiting = true
          ciLogNextFrame(proc() = scrollOnceAttached(frame + 1))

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
    # Where the reader had the lines: clearing them resets it.
    var savedTop = -1.0
    when defined(js):
      when N is isonim_dom.Element:
        if not linesHost.isNil:
          savedTop = ciLogScrollTopOf(linesHost)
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
        # Design System badges (D-73), in sentence case.
        span(class = "ci-pill-ro"):
          text "Read-only"
        if tab.isLiveStreaming:
          span(class = "ci-live-indicator"):
            text "Live"
        if tab.subtitle.len > 0:
          span(class = "ci-virtual-log-subtitle"):
            text tab.subtitle
        span(class = "ci-virtual-log-uri ci-mono"):
          text tab.uri
    r.appendChild(headerInfoNode, meta)

    let matchCountText =
      if tab.searchQuery.len == 0: ""
      elif tab.searchMatches.len == 0: "0 matches"
      else: $(tab.activeMatchIdx + 1) & "/" & $tab.searchMatches.len

    let errCount = tab.errorLineIndices.len
    # Labelled shared buttons, as BUILD's bar (D-71): no typed arrows,
    # ticks or play marks. Search steps are chevron icon buttons (D-57).
    let controls = ui(r):
      tdiv(class = "ci-virtual-log-controls-inner"):
        # D-137: Follow output turns one setting on and off, so it is the
        # shared checkbox with its words, box first (`.ct-check-button`,
        # checkmark.styl); it was a switch (D-127), and before that a
        # button that turned brand-tinted when on.  First in the row, before
        # the buttons ("arrange check box first", Nikolay 2026-12-28).
        button(class = (if tab.autoTail: "ct-check-button ci-autotail-btn active"
                        else: "ct-check-button ci-autotail-btn"),
               `type` = "button", role = "checkbox",
               `aria-checked` = (if tab.autoTail: "true" else: "false"),
               onclick = proc() = vm.toggleVirtualAutoTail(uri)):
          span(class = "ct-checkmark", `aria-hidden` = "true",
               `data-state` = (if tab.autoTail: "checked" else: "unchecked")):
            discard
          span(class = "ct-check-button-label"):
            text "Follow output"
        if tab.searchQuery.len > 0:
          span(class = "ci-search-badge"):
            text ("Find: " & tab.searchQuery & " (" & matchCountText & ")")
          button(class = "ct-button-image-sm-secondary ci-search-prev-btn",
                 `aria-label` = "Previous match", title = "Previous match",
                 onclick = proc() = discard vm.prevVirtualSearchMatch(uri)):
            discard
          button(class = "ct-button-image-sm-secondary ci-search-next-btn",
                 `aria-label` = "Next match", title = "Next match",
                 onclick = proc() = discard vm.nextVirtualSearchMatch(uri)):
            discard
        if errCount > 0:
          button(class = "ct-button-md-secondary ci-action-btn ci-error-jump-btn",
                 onclick = proc() = discard vm.jumpToNextVirtualError(uri)):
            text ("Next error (" & $errCount & ")")
        if tab.traceId.isSome and tab.traceId.get().len > 0:
          button(class = "ct-button-md-secondary ci-action-btn ci-open-trace-btn",
                 onclick = proc() = discard vm.openTraceFromVirtualFile(uri)):
            text "Open trace"
    r.appendChild(controlsHost, controls)

    let activeMatchLineIdx =
      if tab.activeMatchIdx >= 0 and tab.activeMatchIdx < tab.searchMatches.len:
        tab.searchMatches[tab.activeMatchIdx]
      else: -1

    for idx, line in tab.lines:
      var lineCls = "ci-log-line"
      # An error row (faint red) or a warning row (quieter, its own look);
      # the model makes the two exclusive (virtual_file_model.nim).
      if line.isError:
        lineCls.add(" ci-log-line--error")
      elif line.isWarning:
        lineCls.add(" ci-log-line--warning")
      if idx == activeMatchLineIdx:
        lineCls.add(" ci-log-line--active-match")
      elif idx in tab.searchMatches:
        lineCls.add(" ci-log-line--match")

      var contentNode, numNode: N
      let rowNode = ui(r):
        tdiv(class = lineCls):
          span(ref = numNode, class = "ci-log-lineno"):
            discard
          if line.pid.isSome:
            span(class = "ci-log-pid"):
              text ("[" & $line.pid.get() & "]")
          span(ref = contentNode, class = "ci-log-text"):
            discard
      r.setAttribute(rowNode, "data-ct-line", $line.lineNumber)
      # The number is drawn by CSS from `data-line` (BUILD's gutter, D-71),
      # so a copied line is the log's text alone.
      r.setAttribute(numNode, "data-line", $line.lineNumber)
      for sp in line.spans:
        r.appendChild(contentNode, renderLogSpan[R, N](r, sp))
      r.appendChild(linesHost, rowNode)

    let target = ciLogScrollTarget(scroll, tab)
    when defined(js):
      when N is isonim_dom.Element:
        # A draw that asks for nothing still makes a scroll a detached draw
        # asked for.
        let asked = if target != 0: target else: pending
        if ciLogIsConnected(linesHost):
          pending = 0
          scrollLines(asked, savedTop)
        else:
          pending = asked
          if pending != 0 and not waiting:
            waiting = true
            ciLogNextFrame(proc() = scrollOnceAttached(1))
    discard target
    discard savedTop

  root
