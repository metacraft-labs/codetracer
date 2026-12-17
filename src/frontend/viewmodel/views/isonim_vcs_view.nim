## IsoNim DOM view for the VCS / DeepReview changed-files panel.
##
## Commit graph
## ------------
## ``renderCommitGraph`` renders each commit as an accordion row.  The left
## side is a grid of ``VCSGraphCell`` lane columns (vertical lines + dots
## drawn with CSS ``::before`` / ``::after`` pseudo-elements using
## ``currentColor``).  The right side shows the abbreviated commit message and
## a relative timestamp.
##
## Accordion expand / collapse
## ---------------------------
## Clicking a commit header either selects + expands it (loading ``changedFiles``
## inline under the row) or, if it was already selected, collapses it (setting
## ``selectedCommitIndex`` to -1).  Only one commit is expanded at a time.
##
## Infinite scroll
## ---------------
## A sentinel ``<div>`` is appended after the last commit row.  On JS targets
## an ``IntersectionObserver`` watches the sentinel; when it becomes visible
## (user has scrolled near the bottom) ``callbacks.onLoadMoreCommits`` fires to
## fetch the next page.  A "Loading…" row is shown while ``vm.loadingMore`` is
## true.
##
## One view for every renderer (Shared-DOM-Front-Ends D6): the panel is
## `renderVCSPanel[R, N]`, and what only a browser does — the sentinel's
## observer, the tooltip, modifier keys on a click, the scroll position kept
## across a rebuild — is a decoration of the helpers below, made only when
## `N` is the browser's element.

import std/[strformat, strutils]
when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation
  import ./keyboard_focus

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  # The browser instantiation needs the WebRenderer procs in scope.
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/vcs_vm

export signals, computation, components

const VCSContainerClass* = "component-container vcs-container"
const VCSNoRepoClass* = "vcs-no-repo"
const VCSNoFilesText* = VCSNoChangedFilesText


## Branch lane colour palette — cycled by ``VCSGraphCell.colorIdx``.
## Values are chosen to harmonise with the CodeTracer dark-theme design system
## (CT_SECONDARY_BLUE, VALUE_RESULT_COLOR, etc.) while giving enough contrast
## to distinguish adjacent lanes.
const branchColors* = [
  "#93c5fd",  ## colors-ui-icon-information-primary (blue-300)
  "#FB923C",  ## orange    — aligns with VALUE_RESULT_COLOR
  "#4ADE80",  ## green
  "#F472B6",  ## pink
  "#38BDF8",  ## sky blue
  "#A78BFA",  ## purple    — aligns with VALUE_NAME_COLOR
]

type
  VCSCallbacks* = object
    onToggleBranchDropdown*: proc()
    onCheckoutBranch*: proc(branch: string)
    onSelectCommit*: proc(index: int)
    ## Toggle the accordion for commit at ``index``.
    ## Collapses if already selected; selects + loads files otherwise.
    ## Toggle accordion for commit at ``index``.
    ## ``ctrl`` = Ctrl/Meta held → toggle individual without clearing others.
    ## ``shift`` = Shift held → select range from last-clicked to ``index``.
    ## Neither → exclusive select (clears others) or collapse if already sole.
    onToggleCommitExpand*: proc(index: int; ctrl: bool; shift: bool)
    ## A plain click on commit ``index``: open its whole-commit unified diff
    ## (``target`` is ``commit:<hash>``) and expand it in the tree
    ## (VCS-Panel.md, "Commit History", the owner's 2026-10-23 decision).
    onOpenCommit*: proc(index: int; target: string)
    ## Called when the scroll sentinel becomes visible so the next page of
    ## commits can be appended.
    onLoadMoreCommits*: proc()
    ## Row click.  ``path`` is the repository-relative file path; ``target``
    ## is what the click opens in unified-diff mode: ``file:<path>`` for a
    ## working-tree or review row, and the commit's whole-commit document,
    ## ``commit:<hash>``, for a row under an expanded commit — the host
    ## scrolls that document to ``path`` (VCS-Panel.md, "Changed Files").  ``status`` is the row's diff status letter: the open
    ## decision needs it (a deleted file has no source to open — see
    ## ``VCSVM.openActionFor``), and only the row knows it, since row indices
    ## mean different things in the changed-files list and in an expanded
    ## commit's accordion.
    onSelectFile*: proc(index: int; path, target, status: string)
    onToggleUnifiedDiff*: proc()
    ## The review's trace-context selector changed (DeepReview mode only).
    ## ``id`` is the ``VCSTraceContextRow.id`` of the chosen context.
    onSetTraceContext*: proc(id: int)
    onRefresh*: proc()
    onOpenFileDiff*: proc(target: string)
    ## Discard working-tree edits for a single tracked path (`git restore --`).
    onDiscardFile*: proc(path: string)
    ## Discard working-tree edits for all tracked working-tree paths.
    onDiscardAll*: proc()

# ---------------------------------------------------------------------------
# CSS class helpers
# ---------------------------------------------------------------------------

proc statusClass*(status: string): string =
  case status
  of "?", "untracked": "vcs-status-untracked"
  of "A", "added": "vcs-status-added"
  of "D", "deleted": "vcs-status-deleted"
  of "M", "modified": "vcs-status-modified"
  of "R", "renamed": "vcs-status-renamed"
  of "C", "copied": "vcs-status-copied"
  else: "vcs-status-other"

proc statusLabel*(status: string): string = vcsStatusLabel(status)

proc accordionFileStatusClass*(status: string): string =
  ## CSS class for the coloured status letter inside an expanded accordion row.
  case status
  of "A", "added":    "vcs-accordion-file-status vcs-accordion-status-added"
  of "D", "deleted":  "vcs-accordion-file-status vcs-accordion-status-deleted"
  of "M", "modified": "vcs-accordion-file-status vcs-accordion-status-modified"
  of "C", "copied":   "vcs-accordion-file-status vcs-accordion-status-copied"
  of "R", "renamed":  "vcs-accordion-file-status vcs-accordion-status-renamed"
  else:               "vcs-accordion-file-status vcs-accordion-status-other"

proc commitHeaderClass*(selected: bool): string =
  if selected: "vcs-commit-header vcs-commit-header-selected"
  else: "vcs-commit-header"

proc fileRowClass*(selected: bool): string =
  if selected: "vcs-file-item vcs-file-selected" else: "vcs-file-item"

proc toggleButtonClass*(active: bool): string =
  if active: "vcs-toggle-button vcs-toggle-active" else: "vcs-toggle-button"

proc abbreviateRelTime*(t: string): string =
  ## Convert a git ``%cr`` relative-time string to a compact abbreviated form.
  ##
  ## Git produces strings like "3 seconds ago", "5 minutes ago", "2 hours ago",
  ## "4 days ago", "2 weeks ago", "3 months ago", "1 year ago".
  ## We strip " ago", split on the first space, parse the number, and map the
  ## unit word to its abbreviation:  s  m  h  d  w  mo  y
  var s = t
  const ago = " ago"
  if s.len > ago.len and s[s.len - ago.len .. ^1] == ago:
    s = s[0 .. s.len - ago.len - 1]
  let sp = s.find(' ')
  if sp < 0:
    return s   # "yesterday", "today", etc. — return as-is
  let numStr = s[0 ..< sp]
  if numStr.len == 0 or not numStr.allCharsInSet({'0'..'9'}):
    # No count in front: git's "in the future" (a commit dated after the
    # clock) — shown as git wrote it, not glued into "inthe future".
    return s
  let unit   = s[sp + 1 .. ^1]
  let abbr =
    if unit.startsWith("second"):   "s"
    elif unit.startsWith("minute"): "m"
    elif unit.startsWith("hour"):   "h"
    elif unit.startsWith("day"):    "d"
    elif unit.startsWith("week"):   "w"
    elif unit.startsWith("month"):  "mo"
    elif unit.startsWith("year"):   "y"
    else: unit
  numStr & abbr

# `changedFilesHeaderText` is the ViewModel's (`vcs_vm`), so the native
# front-ends' review header reads the same words (PLAT-54).

# ---------------------------------------------------------------------------
# Callback dispatch helpers
# ---------------------------------------------------------------------------

proc invokeToggleBranchDropdown(vm: VCSVM; callbacks: VCSCallbacks) =
  if callbacks.onToggleBranchDropdown != nil:
    callbacks.onToggleBranchDropdown()
  else:
    vm.branchDropdownOpen.val = not vm.branchDropdownOpen.val

proc invokeCheckoutBranch(callbacks: VCSCallbacks; branch: string) =
  if callbacks.onCheckoutBranch != nil:
    callbacks.onCheckoutBranch(branch)

proc invokeSelectCommit(vm: VCSVM; callbacks: VCSCallbacks; index: int) =
  if callbacks.onSelectCommit != nil:
    callbacks.onSelectCommit(index)
  else:
    vm.selectedCommitIndices.val = @[index]

proc invokeToggleCommitExpand*(vm: VCSVM; callbacks: VCSCallbacks;
                               index: int; ctrl: bool; shift: bool) =
  ## Toggle accordion for the given commit index.
  ## Falls back to simple exclusive-select logic when no callback is registered
  ## (unit tests / mock renderer), ignoring modifier keys in that case.
  if callbacks.onToggleCommitExpand != nil:
    callbacks.onToggleCommitExpand(index, ctrl, shift)
  else:
    let cur = vm.selectedCommitIndices.val
    if cur == @[index]:
      vm.selectedCommitIndices.val = @[]
    else:
      vm.selectedCommitIndices.val = @[index]

proc invokeOpenCommit(vm: VCSVM; callbacks: VCSCallbacks; index: int;
                      target: string) =
  ## Open commit ``index``'s whole-commit diff. With no host callback (the
  ## headless renderers) the commit is expanded, which is the half of the
  ## click the ViewModel owns.
  if callbacks.onOpenCommit != nil:
    callbacks.onOpenCommit(index, target)
  elif index notin vm.selectedCommitIndices.val:
    vm.selectedCommitIndices.val = @[index]

proc invokeSelectFile(callbacks: VCSCallbacks; index: int;
                      path, target, status: string) =
  if callbacks.onSelectFile != nil:
    callbacks.onSelectFile(index, path, target, status)

proc invokeToggleUnifiedDiff(vm: VCSVM; callbacks: VCSCallbacks) =
  if callbacks.onToggleUnifiedDiff != nil:
    callbacks.onToggleUnifiedDiff()
  else:
    # Fallback for unit tests / the mock renderer: flip the view mode, which
    # is what the toggle controls.  It must NOT flip `unifiedDiffActive` —
    # that would replace the commit history with a diff, the regression
    # reported in issue #561.
    vm.viewMode.val =
      if vm.viewMode.val == vmUnifiedDiff: vmOpenFile else: vmUnifiedDiff

proc invokeSetTraceContext(vm: VCSVM; callbacks: VCSCallbacks; id: int) =
  ## Follows the ``invokeToggleUnifiedDiff`` pattern: the host owns the real
  ## effect (re-deriving the review overlay from the newly selected
  ## recording), and the VM-level fallback keeps the control exercisable from
  ## the MockRenderer path, where no host callback is registered.
  if callbacks.onSetTraceContext != nil:
    callbacks.onSetTraceContext(id)
  else:
    vm.setSelectedTraceContextId(id)

proc invokeRefresh(callbacks: VCSCallbacks) =
  if callbacks.onRefresh != nil:
    callbacks.onRefresh()

proc invokeOpenFileDiff*(callbacks: VCSCallbacks; target: string) =
  if callbacks.onOpenFileDiff != nil:
    callbacks.onOpenFileDiff(target)

proc invokeDiscardFile*(callbacks: VCSCallbacks; path: string) =
  if callbacks.onDiscardFile != nil and path.len > 0:
    callbacks.onDiscardFile(path)

proc invokeDiscardAll*(callbacks: VCSCallbacks) =
  if callbacks.onDiscardAll != nil:
    callbacks.onDiscardAll()

# ---------------------------------------------------------------------------
# IntersectionObserver sentinel (JS only)
# ---------------------------------------------------------------------------

when defined(js):
  when not declared(isonim_dom.preventDefault):
    proc preventDefault(ev: isonim_dom.Event) {.importcpp: "#.preventDefault()".}
  when not declared(isonim_dom.stopPropagation):
    proc stopPropagation(ev: isonim_dom.Event) {.importcpp: "#.stopPropagation()".}
  proc shiftKey(ev: isonim_dom.Event): bool {.importjs: "!!#.shiftKey".}
  proc ctrlOrMetaKey(ev: isonim_dom.Event): bool {.importjs: "(function(ev) { return !!(ev.ctrlKey || ev.metaKey); })(#)".}

  ## Attach an IntersectionObserver to ``el``.  When the element becomes
  ## visible in its scroll container (threshold 0.1), ``cb`` is invoked once.
  ## The observer is persistent so that successive scroll-to-bottom events
  ## keep loading pages automatically.
  proc setupScrollSentinel(el: isonim_dom.Element; cb: proc())
    {.importjs: """(function(el, cb) {
      if (typeof IntersectionObserver === 'undefined') return;
      var io = new IntersectionObserver(function(entries) {
        if (entries[0] && entries[0].isIntersecting) { cb(); }
      }, { threshold: 0.1 });
      io.observe(el);
    })(#, #)""".}

proc attachScrollSentinel[R, N](r: R; sentinel: N; callbacks: VCSCallbacks) =
  ## In a browser, load the next page of commits when `sentinel` scrolls into
  ## view. Other renderers have no scrolling; their tests call
  ## `onLoadMoreCommits` directly.
  when defined(js):
    when N is isonim_dom.Element:
      if callbacks.onLoadMoreCommits == nil:
        return
      setupScrollSentinel(sentinel, callbacks.onLoadMoreCommits)

proc appendRenderedChild[R, N](r: R; host, child: N) =
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin appendChild
  r.appendChild(host, child)

when defined(js):
  proc setInnerHtmlJS(node: isonim_dom.Element; html: cstring)
    {.importjs: "#.innerHTML = #".}

proc setInnerHtml[R, N](r: R; node: N; html: string) =
  ## Set the inner HTML of `node`. ``renderBranchPicker`` uses this to inject
  ## the chevron SVG, which only a browser draws; elsewhere it is a no-op.
  when defined(js):
    when N is isonim_dom.Element:
      setInnerHtmlJS(node, cstring(html))

proc attachFileDiffClick[R, N](r: R; btn: N; callbacks: VCSCallbacks;
                               target: string) =
  ## Marks `btn` as the element whose press opens `target`'s diff: the pointer
  ## row `vcs.open-file-diff`, performed by the front-end on the element's
  ## `data-ct-vcs-file-diff` (on the desktop `ui/vcs.nim`'s procedure, which
  ## also keeps the press from reaching the row underneath).
  mixin setAttribute
  r.setAttribute(btn, "data-ct-vcs-file-diff", target)

proc renderBranchOption[R](r: R; vm: VCSVM; callbacks: VCSCallbacks;
                           branch: string): auto =
  let branchName = branch
  let isActive = branchName == vm.currentBranch.val
  let itemClass = if isActive: "ct-menu-item ct-menu-item--chosen"
                  else: "ct-menu-item"
  ui(r):
    tdiv(class = itemClass, role = "button", tabindex = "-1",
         onclick = proc() =
           callbacks.invokeCheckoutBranch(branchName)):
      span(class = "ct-menu-item-label"):
        text branchName

# ---------------------------------------------------------------------------
# Commit header click with modifier-key detection
# ---------------------------------------------------------------------------
#
# A plain ``onclick = proc()`` in the DSL cannot read Shift / Ctrl state.
# These procs attach a native click listener so modifier keys are passed
# through to the toggle callback, enabling ctrl+click (toggle one) and
# shift+click (select range) multi-select.

proc attachCommitClick[R, N](r: R; header: N; vm: VCSVM;
                             callbacks: VCSCallbacks; index: int;
                             target: string) =
  ## A plain click on commit `index`'s header opens its whole-commit diff
  ## (`target`) and expands it; Ctrl/Meta- and Shift-clicks only change which
  ## commits are expanded, which needs the browser's modifier keys.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin addEventListener
  template plainClick() =
    r.addEventListener(header, "click", proc() =
      vm.invokeOpenCommit(callbacks, index, target))
  when defined(js):
    when N is isonim_dom.Element:
      isonim_dom.addEventListener(isonim_dom.Node(header), cstring"click",
        proc(ev: isonim_dom.Event) =
          let ctrl = ev.ctrlOrMetaKey()
          let shift = ev.shiftKey()
          if ctrl or shift:
            vm.invokeToggleCommitExpand(callbacks, index, ctrl, shift)
          else:
            vm.invokeOpenCommit(callbacks, index, target))
    else:
      plainClick()
  else:
    plainClick()

proc attachCommitToggle[R, N](r: R; toggle: N; vm: VCSVM;
                              callbacks: VCSCallbacks; index: int) =
  ## Marks the commit's expand control: the pointer row `vcs.toggle-commit`,
  ## performed by the front-end on its `data-ct-vcs-commit-toggle` (on the
  ## desktop `ui/vcs.nim`'s procedure: it expands or collapses the commit in
  ## the tree, and the press does not reach the header, which would open the
  ## commit's diff).
  mixin setAttribute
  r.setAttribute(toggle, "data-ct-vcs-commit-toggle", $index)

# ---------------------------------------------------------------------------
# Commit-detail tooltip
# ---------------------------------------------------------------------------
#
# A single fixed-position tooltip div appended to document.body is shared
# across all commit rows.  Hover events populate and reposition it via
# showVCSTooltip / hideVCSTooltip.  position:fixed lets it escape the
# panel's overflow:hidden.  Fade-in/out is driven by CSS opacity transition.

when defined(js):
  proc showVCSTooltip(hash, fullHash, author, date: cstring;
                       anchorEl: isonim_dom.Element)
    {.importjs: """(function(h, fh, a, d, el) {
      var tip = document.getElementById('vcs-commit-tooltip');
      if (!tip) return;
      if (window.__vcsTooltipTimer) { clearTimeout(window.__vcsTooltipTimer); window.__vcsTooltipTimer = null; }
      if (window.__vcsTooltipHideTimer) { clearTimeout(window.__vcsTooltipHideTimer); window.__vcsTooltipHideTimer = null; }
      var dot = tip.querySelector('.vcs-tip-dot');
      if (dot) {
        var parts = a.trim().split(/\s+/);
        dot.textContent = parts.length >= 2
          ? (parts[0][0] + parts[parts.length - 1][0]).toUpperCase()
          : (a[0] || '').toUpperCase();
      }
      var hs = tip.querySelector('.vcs-tip-hash');
      if (hs) hs.textContent = h;
      var dt = tip.querySelector('.vcs-tip-date');
      if (dt) dt.textContent = d;
      var cm = tip.querySelector('.vcs-tip-commit');
      if (cm) cm.textContent = fh;
      var au = tip.querySelector('.vcs-tip-author');
      if (au) au.textContent = a;
      // Beside the row when the window has room there (the side panel in the
      // app), otherwise under it, or over it near the bottom, always inside
      // the window: a row as wide as the window put it off-screen (D-63).
      var EDGE = 8, GAP = 4;
      var rect = el.getBoundingClientRect();
      tip.style.left = '0px';
      tip.style.top = '0px';
      var w = tip.offsetWidth, ht = tip.offsetHeight;
      var left, top;
      if (rect.right + 8 + w <= innerWidth - EDGE) {
        left = rect.right + 8;
        top = Math.min(rect.top, innerHeight - ht - EDGE);
      } else {
        left = Math.min(rect.left + 24, innerWidth - w - EDGE);
        top = rect.bottom + GAP + ht <= innerHeight - EDGE || rect.top - GAP - ht < EDGE
          ? rect.bottom + GAP : rect.top - GAP - ht;
      }
      tip.style.left = Math.max(EDGE, left) + 'px';
      tip.style.top = Math.max(EDGE, top) + 'px';
      window.__vcsTooltipTimer = setTimeout(function() {
        tip.style.opacity = '1';
        tip.style.visibility = 'visible';
        tip.style.pointerEvents = 'auto';
        window.__vcsTooltipTimer = null;
      }, 500);
    })(#, #, #, #, #)""".}

  proc hideVCSTooltip()
    {.importjs: """(function() {
      if (window.__vcsTooltipTimer) { clearTimeout(window.__vcsTooltipTimer); window.__vcsTooltipTimer = null; }
      var tip = document.getElementById('vcs-commit-tooltip');
      if (!tip) return;
      window.__vcsTooltipHideTimer = setTimeout(function() {
        tip.style.opacity = '0';
        tip.style.visibility = 'hidden';
        tip.style.pointerEvents = 'none';
        window.__vcsTooltipHideTimer = null;
      }, 100);
    })()""".}

  proc ensureTooltipInBodyJS(el: isonim_dom.Element)
    {.importjs: """(function(tip) {
      var existing = document.getElementById('vcs-commit-tooltip');
      if (existing && existing !== tip) existing.parentNode.removeChild(existing);
      tip.style.pointerEvents = 'none';
      tip.addEventListener('mouseenter', function() {
        if (window.__vcsTooltipHideTimer) { clearTimeout(window.__vcsTooltipHideTimer); window.__vcsTooltipHideTimer = null; }
      });
      tip.addEventListener('mouseleave', function() {
        tip.style.opacity = '0';
        tip.style.visibility = 'hidden';
        tip.style.pointerEvents = 'none';
      });
      var copyBtn = tip.querySelector('.vcs-tip-copy');
      if (copyBtn) {
        copyBtn.addEventListener('click', function(e) {
          e.stopPropagation();
          if (copyBtn.classList.contains('copied')) return;
          var hash = tip.querySelector('.vcs-tip-hash');
          var date = tip.querySelector('.vcs-tip-date');
          var commit = tip.querySelector('.vcs-tip-commit');
          var author = tip.querySelector('.vcs-tip-author');
          var text = [
            hash ? hash.textContent : '',
            date ? 'DATE: ' + date.textContent : '',
            commit ? 'COMMIT: ' + commit.textContent : '',
            author ? 'AUTHOR: ' + author.textContent : ''
          ].filter(Boolean).join('\n');
          function showCopied() {
            copyBtn.classList.add('copied');
            setTimeout(function() { copyBtn.classList.remove('copied'); }, 2500);
          }
          if (navigator.clipboard) {
            navigator.clipboard.writeText(text).then(showCopied).catch(showCopied);
          } else {
            var ta = document.createElement('textarea');
            ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
            document.body.appendChild(ta); ta.select(); document.execCommand('copy');
            document.body.removeChild(ta);
            showCopied();
          }
        });
      }
      document.body.appendChild(tip);
    })(#)""".}

proc attachTooltipToBody[R, N](r: R; tooltip: N) =
  ## Move the shared tooltip to the document body (browser only).
  when defined(js):
    when N is isonim_dom.Element:
      ensureTooltipInBodyJS(tooltip)

proc attachCommitTooltip[R, N](r: R; header: N;
                               hash, fullHash, author, date: string) =
  ## Show the commit's details while the pointer is over its header
  ## (browser only).
  when defined(js):
    when N is isonim_dom.Element:
      let h  = cstring(hash)
      let fh = cstring(fullHash)
      let a  = cstring(author)
      let d  = cstring(date)
      isonim_dom.addEventListener(isonim_dom.Node(header), cstring"mouseenter",
        proc(ev: isonim_dom.Event) = showVCSTooltip(h, fh, a, d, header))
      isonim_dom.addEventListener(isonim_dom.Node(header), cstring"mouseleave",
        proc(ev: isonim_dom.Event) = hideVCSTooltip())

# ---------------------------------------------------------------------------
# Branch picker
# ---------------------------------------------------------------------------

const chevronDownSvg = """<svg width="9" height="5" viewBox="0 0 9 5" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M0.353516 0.353577L4.35352 4.35358L8.35352 0.353576" stroke="currentColor" stroke-linejoin="round"/></svg>"""
const chevronUpSvg  = """<svg width="9" height="5" viewBox="0 0 9 5" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M8.35352 4.35358L4.35352 0.353577L0.353516 4.35358" stroke="currentColor" stroke-linejoin="round"/></svg>"""

proc renderBranchPicker[R](r: R; vm: VCSVM; callbacks: VCSCallbacks): auto =
  var chevronHost: typeof(r.createElement("span"))
  var dropdown: typeof(r.createElement("div"))
  let isOpen = vm.branchDropdownOpen.val
  let chevronSvg = if isOpen: chevronUpSvg else: chevronDownSvg
  let panel = ui(r):
    tdiv(class = "vcs-branch-picker"):
      tdiv(class = (if isOpen: "vcs-branch-current vcs-branch-current-open" else: "vcs-branch-current"),
           role = "button", tabindex = "0", `aria-haspopup` = "true",
           `aria-expanded` = (if isOpen: "true" else: "false"),
           onclick = proc() = vm.invokeToggleBranchDropdown(callbacks)):
        span(ref = chevronHost, class = "vcs-branch-chevron")
        span(class = "vcs-branch-name"):
          text vm.currentBranch.val
      if isOpen:
        tdiv(ref = dropdown, class = "vcs-branch-dropdown", tabindex = "-1")
  r.setInnerHtml(chevronHost, chevronSvg)
  if isOpen:
    for branch in vm.branches.val:
      r.appendRenderedChild(dropdown, renderBranchOption(r, vm, callbacks, branch))
  panel

proc parseControlInt(value: string; fallback: int): int =
  try:
    parseInt(value)
  except ValueError:
    fallback

when defined(js):
  proc selectValue(node: isonim_dom.Node): cstring {.importjs: "(#.value || '')".}

proc readSelectedInt[R, N](r: R; node: N; fallback: int): int =
  ## The integer value of the `<select>` `node`, or `fallback`.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin inputValue
  when defined(js):
    when N is isonim_dom.Element:
      parseControlInt($isonim_dom.Node(node).selectValue(), fallback)
    else:
      parseControlInt(r.inputValue(node), fallback)
  else:
    parseControlInt(r.inputValue(node), fallback)

proc renderTraceContextOption[R](r: R; ctx: VCSTraceContextRow;
                                 isSelected: bool): auto =
  ## One entry of the trace-context dropdown.
  ##
  ## ``selected`` is applied imperatively rather than through the DSL because
  ## an attribute is either present or absent: rendering ``selected=""`` for
  ## the unselected options would mark every one of them selected in a real
  ## browser.
  let node = ui(r):
    option(value = $ctx.id):
      text ctx.label
  if isSelected:
    r.setAttribute(node, "selected", "selected")
  node

proc renderTraceContextSelector[R](r: R; vm: VCSVM;
                                   callbacks: VCSCallbacks): auto =
  ## The review's trace-context selector — DeepReview-GUI.md §2, "Trace
  ## context selector → The VCS panel header, populated only in DeepReview
  ## mode", and §6: "The selected trace context can be changed without leaving
  ## the review, from the selector in the VCS panel header".
  ##
  ## The ``deepreview-trace-selector`` / ``deepreview-trace-select`` classes
  ## carry the control's panel-agnostic appearance and the ``vcs-review-*``
  ## classes this panel's own layout.  The former were adopted from the
  ## standalone DeepReview panel rather than duplicated under a new name; that
  ## panel is deleted (DR-R8) and its stylesheet with it, so the rules now
  ## live in ``styles/components/vcs.styl`` and this is their only consumer.
  ## The two-class split is kept because it is a real one: "what the dropdown
  ## looks like" and "how wide it may grow inside a narrow sidebar" are
  ## separate concerns.
  var traceSelect: typeof(r.createElement("select"))
  let selectedId = vm.selectedTraceContextId.val
  let node = ui(r):
    tdiv(class = "deepreview-trace-selector vcs-review-trace-selector"):
      select(ref = traceSelect,
             class = "deepreview-trace-select vcs-review-trace-select",
             onchange = proc() =
               vm.invokeSetTraceContext(
                 callbacks, readSelectedInt(r, traceSelect, selectedId)))
  for ctx in vm.traceContexts.val:
    r.appendRenderedChild(
      traceSelect, renderTraceContextOption(r, ctx, ctx.id == selectedId))
  node

proc renderHeader[R](r: R; vm: VCSVM; callbacks: VCSCallbacks): auto =
  ## The panel header.  In review mode it also carries the two review-only
  ## elements DeepReview-GUI.md §2 assigns to it — the trace-context selector
  ## and the session stats.  Both are gated on ``deepReviewMode`` so a normal
  ## version-control session renders exactly what it rendered before: no
  ## selector, no stats row, no extra vertical space.
  var picker: typeof(r.createElement("div"))
  let node = ui(r):
    tdiv(ref = picker, class = "vcs-branch-picker"):
      tdiv(class = "vcs-branch-current"):
        span(class = "vcs-branch-icon"):
          text vm.headerIcon.val
        span(class = "vcs-branch-name"):
          text vm.headerTitle.val
  if vm.hasTraceContextChoice():
    r.appendRenderedChild(picker, renderTraceContextSelector(r, vm, callbacks))
  if vm.deepReviewMode.val and vm.statsText.val.len > 0:
    let stats = ui(r):
      span(class = "deepreview-stats vcs-review-stats"):
        text vm.statsText.val
    r.appendRenderedChild(picker, stats)
  node

proc renderNoRepo[R](r: R; vm: VCSVM): auto =
  ui(r):
    tdiv(class = VCSNoRepoClass):
      # Painted by CSS: extended-icon-set `type=folder-block`.
      tdiv(class = "vcs-no-repo-icon"): discard
      tdiv(class = "vcs-no-repo-message"):
        text vm.errorMessage.val

# ---------------------------------------------------------------------------
# Commit graph: lane cells, accordion rows, infinite-scroll sentinel
# ---------------------------------------------------------------------------

proc renderGraphLanes[R](r: R; cells: seq[VCSGraphCell];
                          dotLane: int;
                          connectors: seq[VCSGraphConnector];
                          isFirst: bool): auto =
  ## Render the branch-lane graph column for one commit row.
  ##
  ## Lane slots (``div.vcs-gc-slot``, 0.5em wide):
  ##   • ``div.vcs-gc-line``          — full-height bar (gckLine and gckDot).
  ##   • ``div.vcs-gc-line-bot``      — bottom-half bar only; used on the first
  ##                                   (newest) commit so no line appears above it.
  ##   • ``div.vcs-gc-dot``           — filled circle centred on the row (gckDot).
  ##   • ``div.vcs-gc-dot-hollow``    — ring-only circle; used when the commit has
  ##                                   at least one connector (branch-out or merge-in).
  ##
  ## Right-angle connectors (``div.vcs-gc-conn-r`` / ``vcs-gc-conn-l``) are
  ## absolutely positioned in the container and draw a border-based right-angle
  ## curve — right+down or left+down — matching the designer reference style.
  ##
  ## Uses ``if/elif`` not ``case``: IsoNim's ui macro supports ``if/elif``
  ## but may silently mishandle ``case`` inside DSL blocks.
  # Lane slots are 0.5em wide (CSS: flex: 0 0 0.5em).
  # The vertical lane line inside each slot is positioned by CSS as:
  #   left: calc(50% - 0.05em);  width: 0.1em
  # So within a 0.5em slot:
  #   line left edge  = 0.20em  (= 0.25em - 0.05em)
  #   line right edge = 0.30em  (= 0.25em + 0.05em)
  #
  # For lane N (counting from 0), measured from the graph left edge:
  #   line left edge  = N * 0.5em + 0.20em
  #   line right edge = N * 0.5em + 0.30em
  #
  # A connector spanning leftLane→rightLane must start at the left edge of
  # the leftmost line and end at the right edge of the rightmost line:
  #   left  = calc(leftLane  * 0.5em + 0.2em)
  #   width = calc(diffLanes * 0.5em + 0.1em)
  #
  # The 0.1em width absorbs the connector border (box-sizing: border-box)
  # so the border-right / border-left lands exactly on the target lane line.
  # Commits with branch-outs or merge-ins get a hollow ring dot; regular
  # commits with no connectors get the solid filled dot.
  let isHollowDot = connectors.len > 0
  ui(r):
    tdiv(class = "vcs-commit-graph"):
      for cell in cells:
        let color = branchColors[cell.colorIdx mod branchColors.len]
        if cell.kind == gckDot:
          if isHollowDot:
            # Hollow ring: border carries the branch colour; background (centre)
            # is left transparent so the dark panel background shows through.
            # The inline style sets border-color; the CSS class sets border-width/bg.
            if isFirst:
              tdiv(class = "vcs-gc-slot"):
                tdiv(class = "vcs-gc-line-bot",       style = "background:" & color): discard
                tdiv(class = "vcs-gc-dot vcs-gc-dot-hollow", style = "border-color:" & color): discard
            else:
              tdiv(class = "vcs-gc-slot"):
                tdiv(class = "vcs-gc-line",           style = "background:" & color): discard
                tdiv(class = "vcs-gc-dot vcs-gc-dot-hollow", style = "border-color:" & color): discard
          else:
            # Solid filled dot for regular commits (no branch-outs or merge-ins).
            if isFirst:
              tdiv(class = "vcs-gc-slot"):
                tdiv(class = "vcs-gc-line-bot", style = "background:" & color): discard
                tdiv(class = "vcs-gc-dot",      style = "background:" & color): discard
            else:
              tdiv(class = "vcs-gc-slot"):
                tdiv(class = "vcs-gc-line", style = "background:" & color): discard
                tdiv(class = "vcs-gc-dot",  style = "background:" & color): discard
        elif cell.kind == gckLine:
          tdiv(class = "vcs-gc-slot"):
            tdiv(class = "vcs-gc-line", style = "background:" & color): discard
        else:
          tdiv(class = "vcs-gc-slot"): discard
      for conn in connectors:
        let color     = branchColors[conn.colorIdx mod branchColors.len]
        let leftLane  = min(conn.fromLane, conn.toLane)
        let diffLanes = max(conn.fromLane, conn.toLane) - leftLane
        # em-based position/size — tracks the CSS 0.5em slot width at any font size.
        let leftStr  = "calc(" & $leftLane & " * 0.5em + 0.2em)"
        let widthStr = "calc(" & $diffLanes & " * 0.5em + 0.1em)"
        let geom = "left:" & leftStr & ";width:" & widthStr & ";border-color:" & color
        if conn.isTop:
          # Top-half connector: side lane at row top curves into dot lane at centre.
          # fromLane is the side lane (converging), toLane is the dot lane.
          if conn.fromLane < conn.toLane:
            # Side lane is to the LEFT of the dot → conn-tl shape.
            tdiv(class = "vcs-gc-conn-tl", style = geom): discard
          elif conn.fromLane > conn.toLane:
            # Side lane is to the RIGHT of the dot → conn-tr shape.
            tdiv(class = "vcs-gc-conn-tr", style = geom): discard
        else:
          # Bottom-half connector: dot lane at centre curves into new branch at bottom.
          # fromLane is the dot lane, toLane is the new branch lane.
          if conn.fromLane < conn.toLane:
            tdiv(class = "vcs-gc-conn-r", style = geom): discard
          elif conn.fromLane > conn.toLane:
            tdiv(class = "vcs-gc-conn-l", style = geom): discard

proc computeContinuationCells(cells: seq[VCSGraphCell];
                               connectors: seq[VCSGraphConnector]): seq[VCSGraphCell] =
  ## Derive the lane cells that continue below this commit row.
  ## Used to render lane lines through the accordion expanded area so the
  ## graph looks continuous when a commit is expanded.
  ##
  ## Rules per slot:
  ##   gckDot / gckLine → gckLine   (lane continues past this commit)
  ##   gckEmpty + branch-out connector → gckLine (new branch just opened)
  ##   gckEmpty otherwise → gckEmpty (converging lane ended, or unused slot)
  result = newSeq[VCSGraphCell](cells.len)
  for i, cell in cells:
    if cell.kind == gckDot or cell.kind == gckLine:
      result[i] = VCSGraphCell(kind: gckLine, colorIdx: cell.colorIdx)
    else:
      for conn in connectors:
        if not conn.isTop and conn.toLane == i:
          result[i] = VCSGraphCell(kind: gckLine, colorIdx: conn.colorIdx)
          break
      # else stays gckEmpty (zero-value default)

proc renderLaneSpacer[R](r: R; cells: seq[VCSGraphCell]): auto =
  ## Render a graph-column spacer (lines only, no dot, no connectors) for one
  ## row inside the accordion expanded area.  Reuses .vcs-commit-graph /
  ## .vcs-gc-slot / .vcs-gc-line so the lane lines look identical to those
  ## in the surrounding commit header rows.
  ui(r):
    tdiv(class = "vcs-commit-graph"):
      for cell in cells:
        let color = branchColors[cell.colorIdx mod branchColors.len]
        if cell.kind == gckLine:
          tdiv(class = "vcs-gc-slot"):
            tdiv(class = "vcs-gc-line", style = "background:" & color): discard
        else:
          tdiv(class = "vcs-gc-slot"): discard

proc renderAccordionFileRow[R](r: R; callbacks: VCSCallbacks;
                               index: int; file: VCSFileRow;
                               commitHash: string;
                               continuationCells: seq[VCSGraphCell]): auto =
  ## One file row inside an expanded accordion entry.
  ## Layout: [lane-spacer] [status] [filename] [+N -N].
  ## Proc parameters (not loop vars) are used for closure capture so each row
  ## independently captures its own index and path.
  let rowIndex = index
  let rowPath = file.path
  let rowStatus = file.status
  # The row opens the commit's whole-commit document, scrolled to this file;
  # its "View Diff" button opens this file's diff on its own (VCS-Panel.md,
  # "Changed Files").
  let documentTarget = "commit:" & commitHash
  let rowTarget = "commit:" & commitHash & ":" & rowPath

  var rowNode: typeof(r.createElement("div"))
  let row = ui(r):
    tdiv(role = "button", tabindex = "0", ref = rowNode, class = "vcs-accordion-file",
         onclick = proc() =
           callbacks.invokeSelectFile(rowIndex, rowPath, documentTarget,
                                      rowStatus))

  r.appendRenderedChild(rowNode, renderLaneSpacer(r, continuationCells))

  var diffBtn: typeof(r.createElement("span"))
  let content = ui(r):
    tdiv(class = "vcs-accordion-file-body"):
      span(class = accordionFileStatusClass(file.status)):
        text statusLabel(file.status)
      span(class = "vcs-accordion-file-name"):
        text file.baseName
      if file.additions > 0:
        span(class = "vcs-accordion-file-adds"):
          text "+" & $file.additions
      if file.deletions > 0:
        span(class = "vcs-accordion-file-dels"):
          text "-" & $file.deletions
      span(ref = diffBtn, class = "vcs-file-diff-btn", title = "View diff"):
        discard
  r.appendRenderedChild(rowNode, content)
  r.attachFileDiffClick(diffBtn, callbacks, rowTarget)

  row

proc renderCommitRow[R](r: R; vm: VCSVM; callbacks: VCSCallbacks;
                        index: int; commit: VCSCommitRow; isSelected: bool): auto =
  ## Render one accordion entry (header row + optional expanded body).
  ##
  ## ``index`` is a **proc parameter**, not a loop variable, so the click
  ## closure captures a guaranteed-fresh binding for every call.  This is the
  ## standard IsoNim pattern to avoid the Nim/JS closure-capture issue where
  ## all closures in a ``for`` loop share the same mutable loop counter.
  ##
  ## IMPORTANT: IsoNim's ``ui`` macro only handles built-in element keywords
  ## (``tdiv``, ``span``, ``text``, ``if``, ``for`` …).  Arbitrary proc calls
  ## that return nodes inside a ``ui`` block are silently discarded.  That is
  ## why every nested view proc here is appended via ``r.appendRenderedChild``
  ## *outside* its own ``ui`` block — exactly as in ``renderChangedFiles``,
  ## ``renderCommitGraph``, ``renderVCSPanelImpl``, etc.
  var entryNode: typeof(r.createElement("div"))
  let entry = ui(r):
    tdiv(role = "button", tabindex = "0", ref = entryNode, class = "vcs-commit-entry")

  # Header: a flex row whose children are appended manually so that proc calls
  # returning nodes (renderGraphLanes, the body block) are properly added.
  # NOTE: no onclick= here — attachCommitClick wires the native event so that
  # Ctrl/Shift modifier keys are visible to the toggle callback.
  var headerNode: typeof(r.createElement("div"))
  let header = ui(r):
    tdiv(ref = headerNode, class = commitHeaderClass(isSelected))

  let commitTarget = "commit:" & commit.hash
  r.attachCommitClick(headerNode, vm, callbacks, index, commitTarget)

  # Graph lanes column — must be appended outside the ui block (see note above).
  r.appendRenderedChild(headerNode,
    renderGraphLanes(r, commit.graphCells, commit.dotLane,
                     commit.connectors, index == 0))

  # The expand control, the commit message and the relative timestamp. The
  # header itself opens the commit's diff (`attachCommitClick`), so there is
  # no separate button for it.
  var toggleNode: typeof(r.createElement("span"))
  let body = ui(r):
    tdiv(class = "vcs-commit-body"):
      span(ref = toggleNode,
           class = (if isSelected: "vcs-commit-toggle vcs-commit-toggle-open"
                    else: "vcs-commit-toggle"),
           title = (if isSelected: "Collapse" else: "Expand"),
           `aria-expanded` = (if isSelected: "true" else: "false"))
        # No text: the stylesheet paints the Design System chevron (D-57,
        # vcs.styl `.vcs-commit-toggle`), right while folded, down while open.
        # It was a typed "▸" / "▾" triangle.
      span(class = "vcs-commit-msg"):
        text commit.message
      span(class = "vcs-commit-time-col"):
        text abbreviateRelTime(commit.relativeTime)
  r.appendRenderedChild(headerNode, body)
  r.attachCommitToggle(toggleNode, vm, callbacks, index)

  r.attachCommitTooltip(headerNode, commit.hash, commit.fullHash,
                        commit.author, commit.date)

  r.appendRenderedChild(entryNode, header)

  # Expanded body: changed-files list for this commit (when selected).
  # Files are looked up from commitFilesMap keyed by index so multiple commits
  # can be expanded simultaneously without overwriting each other's file list.
  if isSelected:
    let continuationCells = computeContinuationCells(commit.graphCells, commit.connectors)

    # Find this commit's file list in the map.
    var commitFiles: seq[VCSFileRow] = @[]
    for pair in vm.commitFilesMap.val:
      if pair[0] == index:
        commitFiles = pair[1]
        break

    if commitFiles.len == 0:
      # "No changed files" row — same [lane-spacer][content] layout as file
      # rows so the lane lines continue through it without a gap.
      var emptyRowNode: typeof(r.createElement("div"))
      let emptyRow = ui(r):
        tdiv(ref = emptyRowNode, class = "vcs-accordion-file")
      r.appendRenderedChild(emptyRowNode, renderLaneSpacer(r, continuationCells))
      let emptyContent = ui(r):
        tdiv(class = "vcs-accordion-file-body"):
          tdiv(class = "vcs-no-files"):
            text VCSNoFilesText
      r.appendRenderedChild(emptyRowNode, emptyContent)
      r.appendRenderedChild(entryNode, emptyRow)
    else:
      var filesNode: typeof(r.createElement("div"))
      let filesContainer = ui(r):
        tdiv(ref = filesNode, class = "vcs-accordion-files")
      for j, file in commitFiles:
        r.appendRenderedChild(filesNode,
          renderAccordionFileRow(r, callbacks, j, file, commit.hash, continuationCells))
      r.appendRenderedChild(entryNode, filesContainer)

  entry

proc renderCommitGraph[R](r: R; vm: VCSVM; callbacks: VCSCallbacks): auto =
  ## Main commit-graph renderer.
  ##
  ## Produces a scrollable accordion list:
  ## - Each commit has a **header row**: [SVG graph] [message] [relative time].
  ## - The **selected** commit is expanded to show an info bar and an inline
  ##   file list sourced from ``vm.changedFiles``.
  ## - An invisible **sentinel div** at the bottom triggers
  ##   ``onLoadMoreCommits`` via IntersectionObserver when it enters the
  ##   viewport, enabling endless scroll pagination.
  ## - A "Loading…" text row appears while ``vm.loadingMore`` is true.
  var list: typeof(r.createElement("div"))
  var sentinel: typeof(r.createElement("div"))

  let panel = ui(r):
    tdiv(class = "vcs-commit-history"):
      tdiv(ref = list, class = "vcs-commit-list")

  for i, commit in vm.commits.val:
    # Each commit row is rendered by a dedicated proc so the click closure
    # captures ``i`` through a proc parameter — not a for-loop variable — giving
    # each row an independent, correct index capture.
    r.appendRenderedChild(list,
      renderCommitRow(r, vm, callbacks, i, commit,
                      i in vm.selectedCommitIndices.val))

  # Sentinel div at the end of the list.  The IntersectionObserver on JS
  # targets calls onLoadMoreCommits when this div scrolls into view.
  let bottomArea = ui(r):
    tdiv(ref = sentinel, class = "vcs-load-more-sentinel"):
      # Shown while the next page is being fetched; an attribute, so it
      # follows `loadingMore` without rebuilding the list.
      span(class = "vcs-load-more-label",
           display = (if vm.loadingMore.val: "inline" else: "none")):
        text "Loading\xe2\x80\xa6"  # "Loading…" — ellipsis U+2026

  r.appendRenderedChild(list, bottomArea)
  r.attachScrollSentinel(sentinel, callbacks)

  let tooltip = ui(r):
    tdiv(id = "vcs-commit-tooltip", class = "vcs-commit-tooltip"):
      tdiv(class = "vcs-tip-left"):
        span(class = "vcs-tip-hash"): discard
        tdiv(class = "vcs-tip-row"):
          span(class = "vcs-tip-label"): text "DATE:"
          span(class = "vcs-tip-date"): discard
        tdiv(class = "vcs-tip-row"):
          span(class = "vcs-tip-label"): text "COMMIT:"
          span(class = "vcs-tip-commit"): discard
        tdiv(class = "vcs-tip-row"):
          span(class = "vcs-tip-label"): text "AUTHOR:"
          span(class = "vcs-tip-author"): discard
      tdiv(class = "vcs-tip-right"):
        span(class = "vcs-tip-dot"): discard
        span(class = "vcs-tip-copy"): discard
  r.attachTooltipToBody(tooltip)

  panel

# ---------------------------------------------------------------------------
# Changed-files panel (DeepReview mode and unified-diff view)
# ---------------------------------------------------------------------------

proc renderChangedFileRow*[R](r: R; callbacks: VCSCallbacks;
                              index: int; file: VCSFileRow): auto =
  ## Render a single changed-file row.  Extracted into its own proc so the
  ## ``onclick`` closure captures the per-row ``index``/``path`` through
  ## proc parameters — a guaranteed-fresh binding per call.
  ##
  ## Exported because the Agent Harbor Changes panel draws its Code tab's
  ## files with this row (``isonim_agent_harbor_changes_view.nim``, through
  ## ``agent_harbor_changes_code.nim``), so both panels show one row.
  let rowIndex = index
  let rowPath = file.path
  let rowStatus = file.status
  let rowTarget = "file:" & rowPath
  var diffBtn: typeof(r.createElement("span"))
  let row = ui(r):
    tdiv(role = "button", tabindex = "0", class = fileRowClass(file.selected),
         onclick = proc() =
           callbacks.invokeSelectFile(rowIndex, rowPath, rowTarget, rowStatus)):
      span(class = "vcs-file-status " & statusClass(file.status)):
        text statusLabel(file.status)
      span(class = "vcs-file-name"):
        text file.baseName
      if file.additions > 0 or file.deletions > 0:
        span(class = "vcs-file-stats"):
          if file.additions > 0:
            span(class = "vcs-stat-added"):
              text "+" & $file.additions
          if file.deletions > 0:
            span(class = "vcs-stat-deleted"):
              text "-" & $file.deletions
      if file.coverageText.len > 0:
        span(class = "vcs-file-coverage"):
          text file.coverageText
      span(ref = diffBtn, class = "vcs-file-diff-btn", title = "View diff"):
        discard
  r.attachFileDiffClick(diffBtn, callbacks, rowTarget)
  row

proc renderWorkingTreeRow[R](r: R; callbacks: VCSCallbacks;
                             file: VCSFileRow): auto =
  ## One working-tree file: its state letter, its repository path, and (for
  ## tracked files) a Discard button that reverts working-tree edits via
  ## `vcs.discardChanges`. Clicking the row itself opens the file's
  ## working-tree diff (`file:<path>`), the target changed-file rows already
  ## use.
  let rowPath = file.path
  let rowTarget = "file:" & rowPath
  let canDiscard = isDiscardableWorkingFile(file.status)
  var row: typeof(r.createElement("div"))
  let node = ui(r):
    tdiv(ref = row, class = "vcs-file-item vcs-working-file"):
      span(class = "vcs-file-status vcs-working-status " &
                   statusClass(file.status)):
        text statusLabel(file.status)
      span(class = "vcs-file-name vcs-working-path"):
        text rowPath
      if canDiscard:
        button(class = "vcs-working-discard-btn ct-button-text-xs-tertiary",
               `type` = "button",
               title = "Discard changes to " & rowPath,
               `aria-label` = "Discard changes to " & rowPath,
               `data-ct-vcs-discard-path` = rowPath,
               onclick = proc() =
                 callbacks.invokeDiscardFile(rowPath)):
          text "Discard"
  r.attachFileDiffClick(row, callbacks, rowTarget)
  node

proc renderWorkingTree[R](r: R; vm: VCSVM; callbacks: VCSCallbacks): auto =
  ## PLAT-47 deliverable 4 — VCS-Panel.md's normal mode "shows the working
  ## tree state of the current project (modified files, staged changes, ...)":
  ## every changed file with its state, above the commit history.
  var list: typeof(r.createElement("div"))
  let files = vm.workingTreeFiles.val
  let hasDiscardable = vm.discardableWorkingTreePaths().len > 0
  let panel = ui(r):
    tdiv(class = "vcs-working-tree"):
      tdiv(class = "vcs-section-header vcs-working-header"):
        span(class = "vcs-working-title"):
          text VCSWorkingTreeTitle
          span(class = "vcs-working-count"):
            text " (" & $files.len & ")"
        if hasDiscardable:
          button(class = "vcs-working-discard-all-btn ct-button-text-xs-tertiary",
                 `type` = "button",
                 title = "Discard all working-tree changes",
                 `aria-label` = "Discard all working-tree changes",
                 `data-ct-vcs-discard-all` = "1",
                 onclick = proc() =
                   callbacks.invokeDiscardAll()):
            text "Discard all"
      tdiv(ref = list, class = "vcs-file-list vcs-working-list")
  if files.len == 0:
    let empty = ui(r):
      tdiv(class = "vcs-no-files"):
        text VCSCleanTreeText
    r.appendRenderedChild(list, empty)
  else:
    for file in files:
      r.appendRenderedChild(list, renderWorkingTreeRow(r, callbacks, file))
  panel

proc renderChangedFiles[R](r: R; vm: VCSVM;
                           callbacks: VCSCallbacks): auto =
  var list: typeof(r.createElement("div"))
  let panel = ui(r):
    tdiv(class = "vcs-changed-files"):
      tdiv(class = "vcs-section-header"):
        text "Changed Files"
        span(class = "vcs-changed-files-commit"):
          text changedFilesHeaderText(vm)
      tdiv(ref = list, class = "vcs-file-list")
  if vm.changedFiles.val.len == 0:
    let empty = ui(r):
      tdiv(class = "vcs-no-files"):
        text VCSNoFilesText
    r.appendRenderedChild(list, empty)
  else:
    for i, file in vm.changedFiles.val:
      r.appendRenderedChild(list, renderChangedFileRow(r, callbacks, i, file))
  panel

proc renderDiffToggle[R](r: R; vm: VCSVM; callbacks: VCSCallbacks;
                         showRefresh: bool): auto =
  ## The view-mode switch described in VCS-Panel.md ("View mode toggle").
  ## Active = clicking a file opens a unified diff tab; inactive = it opens the
  ## file itself.  It changes only what a click *does*, never what this panel
  ## renders — the commit history stays put either way.
  ##
  ## ``showRefresh`` is false in DeepReview mode: VCS-Panel.md, "DeepReview
  ## Mode" — "File watching: Disabled — the changeset is immutable", so
  ## offering a manual refresh of a static changeset would be a lie.
  var row: typeof(r.createElement("div"))
  let node = ui(r):
    tdiv(ref = row, class = "vcs-diff-toggle"):
      tdiv(class = toggleButtonClass(vm.viewMode.val == vmUnifiedDiff),
           onclick = proc() =
             vm.invokeToggleUnifiedDiff(callbacks)):
        text "Unified Diff"
  if showRefresh:
    let refresh = ui(r):
      tdiv(class = "vcs-refresh",
           onclick = proc() = callbacks.invokeRefresh()):
        text "Refresh"
    r.appendRenderedChild(row, refresh)
  node

# ---------------------------------------------------------------------------
# Scroll-position preservation helpers
# ---------------------------------------------------------------------------
#
# ``createRenderEffect`` calls ``clearChildren(body)`` on every reactive
# update, rebuilding the entire subtree and resetting any scroll position to 0.
# These two procs bracket the clear+rebuild so the commit-list scrollTop
# survives rerenders.  The position is stashed as a JS property directly on
# the ``body`` element so each mounted panel instance is independent.

when defined(js):
  ## Save the scrollTop of the .vcs-commit-list child onto the body element
  ## so it survives the upcoming clearChildren + rebuild cycle.
  proc saveCommitListScroll(body: isonim_dom.Element)
    {.importjs: """(function(body) {
      var list = body.querySelector('.vcs-commit-list');
      if (list) body._vcsScrollTop = list.scrollTop;
    })(#)""".}

  ## Restore the scrollTop saved by saveCommitListScroll onto the newly
  ## created .vcs-commit-list child after the rebuild is complete.
  ## Also dispatches a synthetic mousemove at the last known cursor position so
  ## the browser re-evaluates hover state without requiring the user to move the
  ## mouse — important after load-more triggers a full DOM rebuild.
  ##
  ## A synthetic event does not move CSS `:hover`, and the browser does not
  ## give it to a row that replaced the one under a resting pointer until the
  ## pointer moves: the file row under it lost its View Diff button at every
  ## refresh (every 5 s, or when a commit's files arrived). The row under the
  ## pointer is marked `vcs-pointer-rests` (styled as `:hover`) until the
  ## pointer leaves it.
  proc restoreCommitListScroll(body: isonim_dom.Element)
    {.importjs: """(function(body) {
      var list = body.querySelector('.vcs-commit-list');
      if (list && body._vcsScrollTop != null) list.scrollTop = body._vcsScrollTop;
      if (body._vcsLastMouseX != null) {
        var el = document.elementFromPoint(body._vcsLastMouseX, body._vcsLastMouseY);
        if (el) {
          var row = el.closest && el.closest('.vcs-accordion-file, .vcs-file-item');
          if (row && body.contains(row)) {
            row.classList.add('vcs-pointer-rests');
            row.addEventListener('mouseleave', function() {
              row.classList.remove('vcs-pointer-rests');
            }, { once: true });
          }
          el.dispatchEvent(new MouseEvent('mousemove', {
            bubbles: true, cancelable: true,
            clientX: body._vcsLastMouseX, clientY: body._vcsLastMouseY
          }));
        }
      }
    })(#)""".}

  ## Track cursor position on the panel so restoreCommitListScroll can replay it.
  proc attachMouseTracker(body: isonim_dom.Element)
    {.importjs: """(function(body) {
      if (body._vcsMouseTracked) return;
      body._vcsMouseTracked = true;
      body.addEventListener('mousemove', function(e) {
        body._vcsLastMouseX = e.clientX;
        body._vcsLastMouseY = e.clientY;
      }, { passive: true });
    })(#)""".}

proc keepCommitListScroll[N](body: N; save: bool) =
  ## Save (before a rebuild) or restore (after it) the commit list's scroll
  ## position — a browser's; other renderers do not scroll.
  when defined(js):
    when N is isonim_dom.Element:
      if save: saveCommitListScroll(body) else: restoreCommitListScroll(body)

proc trackMouse[N](body: N) =
  ## Browser only: see `attachMouseTracker`.
  when defined(js):
    when N is isonim_dom.Element:
      attachMouseTracker(body)

# ---------------------------------------------------------------------------
# Top-level panel assembly
# ---------------------------------------------------------------------------

proc renderVCSPanel*[R, N](r: R; vm: VCSVM;
                           callbacks: VCSCallbacks = VCSCallbacks()): N =
  ## The VCS pane: the review's changed files in DeepReview mode, otherwise
  ## the branch picker, the working tree and the commit graph.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin clearChildren
  var body: N
  let panel = ui(r):
    tdiv(class = VCSContainerClass):
      tdiv(ref = body, class = "vcs-panel-body")

  trackMouse(body)

  createRenderEffect proc() =
    keepCommitListScroll(body, save = true)
    r.clearChildren(body)
    if vm.deepReviewMode.val:
      r.appendRenderedChild(body, renderHeader(r, vm, callbacks))
      # The reviewer must be able to choose between the two representations
      # DeepReview-GUI.md §1 promises (unified diff / full file); the switch
      # is the VCS panel's, per §2 "Mode switcher → the VCS panel's view mode
      # toggle".  Refresh is suppressed: the changeset is immutable.
      r.appendRenderedChild(body, renderDiffToggle(r, vm, callbacks,
                                                   showRefresh = false))
      r.appendRenderedChild(body, renderChangedFiles(r, vm, callbacks))
    elif not vm.isGitRepo.val:
      r.appendRenderedChild(body, renderNoRepo(r, vm))
    else:
      r.appendRenderedChild(body, renderBranchPicker(r, vm, callbacks))
      r.appendRenderedChild(body, renderDiffToggle(r, vm, callbacks,
                                                   showRefresh = true))
      r.appendRenderedChild(body, renderWorkingTree(r, vm, callbacks))
      # Commit graph with accordion expand/collapse and infinite-scroll.
      r.appendRenderedChild(body, renderCommitGraph(r, vm, callbacks))
    keepCommitListScroll(body, save = false)

  panel
