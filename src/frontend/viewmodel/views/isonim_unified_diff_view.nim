## IsoNim DOM view for a unified-diff editor tab.
##
## The tab itself is a Monaco editor: its model holds the assembled diff text
## and its decorations carry the added / removed / context classification
## (``viewmodel/viewmodels/diff_document.nim``).  This view is only the chrome
## around it — the hunk editor's toolbar, and the host element Monaco mounts
## into — so that the toolbar stays reactive and headlessly renderable while
## the diff body is a real editor.
##
##   "When the VCS panel's 'Unified Diff' mode is active, clicking a file in
##    the Changed Files list opens a special editor tab that shows the file's
##    diff: Uses the standard CodeTracer Monaco editor"
##   — GUI/Core-Panes/VCS-Panel.md, "Unified Diff View (Editor Integration)"
##
## The editor host is created once, outside the render effect, because a
## reactive rebuild calls ``clearChildren`` on the subtree it owns and that
## would destroy the element Monaco is attached to.  Only the toolbar host is
## rebuilt reactively.

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  # The browser instantiation needs the WebRenderer procs in scope.
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/vcs_vm
import ../viewmodels/diff_document
import ../viewmodels/agent_activity_text

export signals, computation, components

const
  UnifiedDiffContainerClass* = "component-container unified-diff-container"
  UnifiedDiffEditorClass* = "unified-diff-editor"
  UnifiedDiffEmptyClass* = "empty-overlay unified-diff-empty"
    ## Shown instead of the editor when the diff has no files.  The message used
    ## to be the Monaco model's own text, which meant it rendered as a line of
    ## code — mono, left aligned, with a line number beside it.  As a DOM node it
    ## picks up the shared empty-state treatment (`components/empty_states.styl`)
    ## like every other panel's "nothing here" message.
  UnifiedDiffEmptyText* = "No changes to show."
  UnifiedDiffToolbarHostClass* = "unified-diff-toolbar-host"
  UnifiedDiffFileHeaderHostClass* = "unified-diff-file-header-host"
  UnifiedDiffFileHeaderClass* = "unified-diff-file-header"
  UnifiedDiffFileHeaderStatusClass* = "unified-diff-file-header-status"
  UnifiedDiffFileHeaderPathClass* = "unified-diff-file-header-path"
  UnifiedDiffFileHeaderStatsClass* = "unified-diff-file-header-stats"
  UnifiedDiffFileHeaderLinkClass* = "unified-diff-file-header-link"
    ## Added to the heading's path when it opens the full file (every status
    ## but a deletion, whose file no longer exists).
  UnifiedDiffDocumentClass* = "unified-diff-document"
    ## A whole-commit document: one scrolling tab of per-file sections.
  UnifiedDiffDocumentSectionClass* = "unified-diff-document-section"

type
  UnifiedDiffCallbacks* = object
    ## Host effects the toolbar dispatches.  All optional: with none of them
    ## registered the view still renders, which is what the MockRenderer tests
    ## rely on.
    onCopySelectedHunks*: proc()
    onStageSelectedHunks*: proc()
    onDiscardSelectedHunks*: proc()
    onClearSelectedHunks*: proc()
    onOpenFullFile*: proc(path: string)
      ## The heading's file name was clicked: open the full file
      ## (VCS-Panel.md, "Unified Diff View (Editor Integration)").

proc hunkToolbarText*(count: int): string =
  $count & " hunk" & (if count == 1: "" else: "s") & " selected"

proc copyButtonText*(copied: bool): string =
  ## VCS-Panel.md, "Hunk Operations": "Copy — copy selected hunks to clipboard
  ## (as patch format)".  The transient "Copied!" is the only feedback the
  ## clipboard gives.
  if copied: "Copied!" else: "Copy as patch"

proc renderHunkToolbar[R, N](r: R; vm: VCSVM;
                             callbacks: UnifiedDiffCallbacks): N =
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin appendChild
  var actions: N
  let bar = ui(r):
    tdiv(class = "hunk-toolbar"):
      span(class = "hunk-toolbar-count"):
        text hunkToolbarText(vm.selectedHunkCount.val)
      tdiv(ref = actions, class = "hunk-toolbar-actions"):
        # All three are the panels' extra-small text button
        # (`ct-button-text-xs-tertiary`, button.styl), like the State pane's
        # "Show in side panel" (Nikolay, 2026-12-15): no indigo fill.
        button(class = "hunk-toolbar-button ct-button-text-xs-tertiary",
               onclick = proc() =
                 if callbacks.onCopySelectedHunks != nil:
                   callbacks.onCopySelectedHunks()):
          text copyButtonText(vm.hunkCopyFeedback.val)
  # VCS-Panel.md, "DeepReview Mode": "Commit operations: Disabled (read-only
  # view)".  Staging and discarding are offered only where there is a working
  # tree to mutate; selection and copy-as-patch stay available in both modes.
  if vm.mutatingHunkOpsEnabled():
    let stage = ui(r):
      button(class = "hunk-toolbar-button ct-button-text-xs-tertiary",
             onclick = proc() =
               if callbacks.onStageSelectedHunks != nil:
                 callbacks.onStageSelectedHunks()):
        text "Stage hunks"
    r.appendChild(actions, stage)
    let discardHunks = ui(r):
      button(class = "hunk-toolbar-button ct-button-text-xs-tertiary",
             `data-ct-vcs-discard-hunks` = "1",
             onclick = proc() =
               if callbacks.onDiscardSelectedHunks != nil:
                 callbacks.onDiscardSelectedHunks()):
        text "Discard hunks"
    r.appendChild(actions, discardHunks)
  let clear = ui(r):
    button(class = "hunk-toolbar-button hunk-toolbar-button-subtle ct-button-text-xs-tertiary",
           onclick = proc() =
             if callbacks.onClearSelectedHunks != nil:
               callbacks.onClearSelectedHunks()):
      text "Clear"
  r.appendChild(actions, clear)
  bar

proc opensFullFile(entry: DiffFileEntry): bool =
  ## A deleted file has no full file to open.
  not isDeletedStatus(entry.status)

proc headerStatusClass(status: string): string =
  ## The status letter coloured as the VCS panel colours it
  ## (`accordionFileStatusClass`, isonim_vcs_view; Nikolay, 2026-12-15), with
  ## the same design-system tokens (components/unified_diff.styl). Literal
  ## strings, one per status.
  case status
  of "A", "added": "unified-diff-file-header-status vcs-accordion-status-added"
  of "D", "deleted": "unified-diff-file-header-status vcs-accordion-status-deleted"
  of "M", "modified": "unified-diff-file-header-status vcs-accordion-status-modified"
  of "C", "copied": "unified-diff-file-header-status vcs-accordion-status-copied"
  of "R", "renamed": "unified-diff-file-header-status vcs-accordion-status-renamed"
  else: "unified-diff-file-header-status vcs-accordion-status-other"

proc headerPathClass(entry: DiffFileEntry): string =
  if entry.opensFullFile:
    UnifiedDiffFileHeaderPathClass & " " & UnifiedDiffFileHeaderLinkClass
  else:
    UnifiedDiffFileHeaderPathClass

proc openFullFileHandler(callbacks: UnifiedDiffCallbacks;
                         entry: DiffFileEntry): proc() =
  ## A factory, so each heading's handler captures its own path.
  let path = entry.path
  let opens = entry.opensFullFile
  result = proc() =
    if opens and callbacks.onOpenFullFile != nil:
      callbacks.onOpenFullFile(path)

proc renderFileHeader[R, N](r: R; entry: DiffFileEntry;
                            callbacks: UnifiedDiffCallbacks): N =
  ## DeepReview-GUI.md §4.1: "A file header with path and diff metadata".
  ##
  ## It used to be line 1 of the Monaco model.  UD-2 made the model the file
  ## itself and turned Monaco's ``hideUnchangedRegions`` on, and line 1 is
  ## exactly what a collapsed run at the top of a file hides — so a header that
  ## stayed in the model would be visible only on files whose first change is
  ## near the top.  Here it is chrome the reader cannot scroll away from, which
  ## is what a file header should have been all along.
  ui(r):
    tdiv(class = UnifiedDiffFileHeaderClass):
      span(class = headerStatusClass(entry.status)):
        text entry.status
      # VCS-Panel.md: "the path in the heading is a link that opens the full
      # file" — the way to the full file while a click on a file row opens
      # the diff (the owner's 2026-10-23 decision).
      let displayPath = formatDiffDisplayPath(entry.path)
      span(class = headerPathClass(entry),
           title = (if entry.opensFullFile: "Open " & displayPath else: ""),
           onclick = openFullFileHandler(callbacks, entry)):
        text displayPath
      # "+8 -3" as two pieces so each takes its colour — added lines green,
      # removed red, the VCS panel's `vcs-accordion-file-adds` / `-dels`
      # tokens (Nikolay, 2026-12-15). Same text as `fileStatsText`, which
      # still decides whether there is any.
      span(class = UnifiedDiffFileHeaderStatsClass):
        if fileStatsText(entry.additions, entry.deletions).len > 0:
          span(class = "unified-diff-file-header-adds"):
            text "+" & $entry.additions
          text " "
          span(class = "unified-diff-file-header-dels"):
            text "-" & $entry.deletions

proc renderUnifiedDiffTab*[R, N](r: R; vm: VCSVM;
                                  editorHostId = "unifiedDiffEditor-0";
                                  callbacks = UnifiedDiffCallbacks()): N =
  ## The tab's chrome and the element Monaco mounts into, for every renderer
  ## (Shared-DOM-Front-Ends D6). The browser host creates the editor after
  ## the tab is in the document (`ui/unified_diff`).
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin clearChildren, appendChild, setAttribute
  var toolbarHost: N
  var fileHeaderHost: N
  var editorHost: N
  var emptyHost: N

  let panel = ui(r):
    tdiv(class = UnifiedDiffContainerClass):
      tdiv(ref = fileHeaderHost, class = UnifiedDiffFileHeaderHostClass)
      tdiv(ref = toolbarHost, class = UnifiedDiffToolbarHostClass)
      tdiv(ref = editorHost, id = editorHostId, class = UnifiedDiffEditorClass)
      tdiv(ref = emptyHost, class = UnifiedDiffEmptyClass):
        text UnifiedDiffEmptyText

  createRenderEffect proc() =
    r.clearChildren(fileHeaderHost)
    # One row per file the document actually renders, in document order.  A
    # review's tab always names exactly one file (§4.1, "Each diff tab shows a
    # single file"); a git target can name several, and each keeps its own row.
    for entry in diffPairFor(vm).files:
      r.appendChild(fileHeaderHost,
                    renderFileHeader[R, N](r, entry, callbacks))

  createRenderEffect proc() =
    r.clearChildren(toolbarHost)
    if vm.hunkToolbarVisible.val and vm.selectedHunkCount.val > 0:
      r.appendChild(toolbarHost, renderHunkToolbar[R, N](r, vm, callbacks))

  # Swap the editor for the empty-state message when there is nothing to diff.
  # Toggled by class rather than by inserting/removing the node, because the
  # editor host next to it must survive untouched — Monaco is attached to it.
  createRenderEffect proc() =
    let isEmpty = vm.diffFiles.val.len == 0
    r.setAttribute(emptyHost, "class",
      if isEmpty: UnifiedDiffEmptyClass
      else: UnifiedDiffEmptyClass & " hidden")
    r.setAttribute(editorHost, "class",
      if isEmpty: UnifiedDiffEditorClass & " hidden"
      else: UnifiedDiffEditorClass)

  panel

when defined(js):
  proc scrollSectionToTop(document: isonim_dom.Element; path: cstring)
    {.importjs: """(function(doc, path) {
      var sections = doc.querySelectorAll('.unified-diff-document-section');
      for (var i = 0; i < sections.length; i++) {
        if (sections[i].getAttribute('data-path') === path) {
          sections[i].scrollIntoView({block: 'start'});
          return;
        }
      }
    })(#, #)""".}

when defined(js):
  proc pinSectionHBars(sections: isonim_dom.Element)
    {.importjs: """(function(doc) {
      if (doc.__ctPinHBars) return;
      doc.__ctPinHBars = true;
      var queued = false;
      function pass() {
        queued = false;
        if (!doc.isConnected) return;
        var dr = doc.getBoundingClientRect();
        if (dr.height <= 0) return;
        var bars = doc.querySelectorAll('.ct-shared-editor > .overflow-guard > .scrollbar.horizontal');
        for (var i = 0; i < bars.length; i++) {
          var bar = bars[i];
          var y = 0;
          if (bar.style.display !== 'none' && bar.classList.contains('visible')) {
            var rr = bar.closest('.ct-shared-editor').getBoundingClientRect();
            // The bar's place without the pin: the guard fills the editor.
            var top = rr.top + bar.offsetTop;
            var bottom = top + bar.offsetHeight;
            if (rr.width > 0 && bottom > dr.bottom)
              y = Math.max(dr.bottom - bottom, Math.max(rr.top, dr.top) - top);
          }
          if (bar.__ctPinY !== y) {
            bar.__ctPinY = y;
            bar.style.transform = y ? 'translateY(' + y + 'px)' : '';
          }
        }
      }
      function schedule() {
        if (queued) return;
        queued = true;
        requestAnimationFrame(pass);
      }
      doc.addEventListener('scroll', schedule, {passive: true});
      if (typeof ResizeObserver === 'function') new ResizeObserver(schedule).observe(doc);
      // A bar shows or hides by its class (the editor's render), and a
      // section grows when a region is expanded: both reach the class or
      // the children of something under the column.
      new MutationObserver(schedule).observe(doc,
        {subtree: true, childList: true, attributes: true, attributeFilter: ['class']});
      schedule();
    })(#)""".}
    ## Every file's horizontal bar stays on screen while any of the file is
    ## (Nikolay, 2026-12-21): a section that runs past the bottom of the
    ## pane has its bar drawn at the pane's bottom edge, never above the
    ## section's own top, and back under its last line once that line is in
    ## view. The bar is moved by a transform, so the pass costs no layout
    ## write; it runs at most once a frame, on the column's scroll, its
    ## resize and a bar's class change.

proc scrollToSection*[N](document: N; path: string) =
  ## Bring `path`'s section of `document` to the top (browser only; other
  ## renderers do not scroll). A path with no section scrolls nowhere.
  when defined(js):
    when N is isonim_dom.Element:
      if path.len > 0:
        scrollSectionToTop(document, cstring(path))

proc renderUnifiedDiffDocument*[R, N](
    r: R; vm: VCSVM;
    renderSection: proc(index: int; path: string; host: N)): N =
  ## A whole-commit document (VCS-Panel.md, "Whole-Commit Document"): one
  ## section per file of `vm.diffFiles`, in order, each a host carrying the
  ## file's path that `renderSection` fills with that file's own diff — in
  ## the browser a single-file diff tab with its own Monaco editor, so every
  ## file keeps its language, hunk editor and overlay.
  ##
  ## The document keeps the section of the file last asked for
  ## (`vm.documentScroll`) at the top, and names it in
  ## `data-scrolled-to`, so a headless test can see the request arrive.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin setAttribute
  var sections: N
  let document = ui(r):
    tdiv(class = UnifiedDiffContainerClass & " " & UnifiedDiffDocumentClass):
      tdiv(ref = sections, class = "unified-diff-document-sections")
  indexEach[VCSDiffFileRow, R, N](r, sections,
    proc(): seq[VCSDiffFileRow] = vm.diffFiles.val,
    proc(item: proc(): VCSDiffFileRow, index: int): N =
      let path = item().path
      var host: N
      let section = ui(r):
        tdiv(ref = host, class = UnifiedDiffDocumentSectionClass,
             `data-path` = path)
      renderSection(index, path, host)
      section)
  createRenderEffect proc() =
    let request = vm.documentScroll.val
    r.setAttribute(document, "data-scrolled-to", request.path)
    scrollToSection(document, request.path)
  when defined(js):
    when N is isonim_dom.Element:
      pinSectionHBars(sections)
  document
