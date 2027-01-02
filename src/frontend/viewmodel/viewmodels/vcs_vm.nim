## ViewModel for the VCS / DeepReview changed-files panel.
##
## The legacy ``VCSComponent`` still owns git subprocess calls, file watching,
## hunk patch actions, and cross-panel DeepReview selection.  This VM carries
## the flat render snapshot consumed by the IsoNim VCS view.
##
## Commit graph:
##   Each ``VCSCommitRow`` carries a ``graphCells`` sequence — one
##   ``VCSGraphCell`` per visible branch lane.  The view renders them as a
##   small grid of coloured vertical lines and dots to the left of the commit
##   message, matching the VSCode Git Graph style.
##
## Accordion:
##   ``selectedCommitIndex`` doubles as the accordion open/close state:
##   clicking an already-selected commit sets ``selectedCommitIndex`` to -1
##   (collapsed); clicking a different one selects + expands it, and the view
##   renders ``changedFiles`` inline under that row.
##
## Infinite scroll:
##   ``loadMoreCommits`` asks for the page of history after the rows shown,
##   through the ``VCSCommitPager`` the pane was made with (on the desktop,
##   ``git log --skip``, read without holding the window). The read is an
##   action (``isonim/services/actions``): ``loadingMore`` is derived from it,
##   so the view's loading row shows exactly while a page is being read, and
##   asks that arrive meanwhile — the scroll sentinel fires every time it is
##   attached — join one waiting run instead of reading the page again. The
##   answer is appended only while the list still ends where it ended when
##   the page was asked for, so a page read for a list a reload replaced is
##   dropped; one that arrives after the ViewModel ended is dropped with it.

import std/strutils

import nim_everywhere/async_compat

import isonim/core/[signals, computation, owner]
import isonim/services/actions
import isonim/viewmodel

import ../platform/vcs as platform_vcs
import ../viewport
import ./no_project_folder
export viewport

const
  VCSWorkingTreeTitle* = "Working Tree"
    ## PLAT-47 deliverable 4: the caption of the working tree's changed files
    ## (`VCSVM.workingTreeFiles`) — the desktop's panel section, and the
    ## terminal's and GPUI's VCS panes, say the same words.
  VCSCleanTreeText* = "No changes"
    ## What that section says when the working tree is clean.
  VCSRefreshIntervalMs* = 5000
    ## How often a VCS pane re-reads its repository while it is open: the
    ## desktop's panel (`ui/vcs.nim`'s periodic refresh), the terminal's
    ## (`tui/host/vcs_source`) and GPUI's (`gpui/main.nim`'s tick) — one
    ## interval, so an edit made in another program shows up on every
    ## front-end within the same time.
  ContextExpandStep* = 10
    ## Lines one press of a context-expansion boundary reveals — VCS-Panel.md,
    ## "Unified Diff View (Editor Integration)": "Context expansion controls
    ## (Expand N lines above/below)".
    ##
    ## Carried over unchanged from ``ui/deepreview.nim``'s ``EXPAND_STEP`` so
    ## the gesture reveals as much as the standalone panel's button did.  Since
    ## UD-2 the expansion itself is Monaco's — this is the value the tab hands
    ## it as ``hideUnchangedRegions.revealLineCount``, and the value
    ## ``viewmodels/diff_expansion_menu.nim`` names in the menu, so a drag, a
    ## click, a keypress and the menu's first item cannot disagree.

type
  VCSGraphCellKind* = enum
    gckEmpty  ## no branch passes through this column for this row
    gckLine   ## a branch passes through (vertical line only)
    gckDot    ## this commit lives in this column (circle + line)

  VCSGraphCell* = object
    ## One cell of the commit-graph grid rendered to the left of each commit.
    kind*: VCSGraphCellKind
    colorIdx*: int ## index into the branch colour palette (0-5, cycled)

  VCSGraphConnector* = object
    ## A right-angle connector drawn between two lane columns in one commit row.
    ##
    ## Two kinds exist:
    ##   ``isTop = false`` (bottom connector):
    ##     Drawn from row centre → bottom.  Used at merge commits when a new
    ##     merge-parent lane opens below the dot.  Visual: dot lane at 50%
    ##     curves RIGHT (or LEFT) and runs down to the new lane at 100%.
    ##   ``isTop = true`` (top connector):
    ##     Drawn from row top → centre.  Used when a branch converges back
    ##     onto the dot lane (i.e. it is the common ancestor in the forward
    ##     direction).  Visual: feature lane at 0% curves into the dot lane
    ##     at 50%.
    fromLane*: int   ## source column
    toLane*:   int   ## destination column
    colorIdx*: int   ## branch colour palette index
    isTop*:    bool  ## true → top-half connector; false → bottom-half

  VCSCommitRow* = object
    hash*: string          ## abbreviated SHA-1 for display
    message*: string       ## commit subject
    relativeTime*: string  ## e.g. "3 hours ago"
    date*: string          ## absolute date in YYYY-MM-DD format (git %cs token)
    author*: string        ## author name, shown when the accordion is open
    fullHash*: string      ## full SHA-1, shown in the accordion header
    graphCells*: seq[VCSGraphCell] ## branch-graph columns for this row
    dotLane*: int                        ## column of the commit dot (-1 = none)
    connectors*: seq[VCSGraphConnector]  ## merge/fork connectors for this row
    dotStartsLane*: bool ## the dot opens its line (a branch tip): no line above it
    dotEndsLane*: bool   ## the dot closes its line (a root commit): no line below it
    parents*: seq[string]
      ## Full hashes of the commit's parents (one for an ordinary commit, two
      ## or more for a merge), which the graph above was laid out from. A
      ## host that keeps its own copy of the history rebuilds it from the
      ## rows of a page (`VCSCommitPager.taken`).

  VCSFileRow* = object
    status*: string
    path*: string
    baseName*: string
    additions*: int
    deletions*: int
    coverageText*: string
    selected*: bool

  VCSDiffLineRow* = object
    lineType*: string
    content*: string
      ## The line as the data source wrote it, which is **not** uniformly the
      ## file's own text: see ``diffLineText`` for the one rule that turns it
      ## into that.
    oldLine*: int
    newLine*: int

  VCSHunkRow* = object
    oldStart*: int
    oldCount*: int
    newStart*: int
    newCount*: int
    selected*: bool
    lines*: seq[VCSDiffLineRow]

  VCSDiffFileRow* = object
    fileIndex*: int
    status*: string
    path*: string
    additions*: int
    deletions*: int
    hunks*: seq[VCSHunkRow]
    sourceLines*: seq[string]
      ## The file's full text on the *new* side of the diff, one element per
      ## 1-based source line, or empty when it could not be obtained.
      ##
      ## This is what context expansion reveals from (DeepReview-GUI.md §4.2:
      ## "Context expansion is incremental loading").  It is a plain field
      ## rather than a fetch callback because the two instantiation modes
      ## "differ in where the extra lines come from, and only there": the
      ## review export carries the text in ``DeepReviewFileData.sourceContent``
      ## and normal version-control mode obtains it with ``git show
      ## <rev>:<path>``.  Both answer that question at the data-source edge
      ## (``ui/unified_diff.nim``) and hand the result here, so nothing
      ## downstream — the document builder, the decorations, the overlay —
      ## can tell the modes apart.

  VCSTraceContextRow* = object
    ## One selectable trace context of a review session — the control
    ## DeepReview-GUI.md §2 houses in the VCS panel header ("Trace context
    ## selector → The VCS panel header, populated only in DeepReview mode").
    ##
    ## It mirrors ``DeepReviewTraceContext`` (``common_types/
    ## codetracer_features/deepreview.nim``) reduced to what the header
    ## renders: the id the selection is expressed in, and the label shown in
    ## the dropdown.  It is deliberately a local row type rather than the
    ## store's ``DeepReviewTraceContextEntry`` so that this VM keeps depending
    ## on nothing but IsoNim — the standalone panel that owns that entry type
    ## is deleted in DR-R8.
    id*: int
    label*: string
    recordingId*: string
      ## The recording's canonical id (a UUIDv7 string in CodeTracer's own
      ## store), or ``""`` when the context came from a source that does not
      ## know the id (the native exporter, or a synthesised fallback row).
      ## M-REC-3: renamed from the dormant ``traceId: int``.

  VCSViewMode* = enum
    ## What clicking a file row in the docked panel does — the "View mode
    ## toggle" of `codetracer-specs/GUI/Core-Panes/VCS-Panel.md`.
    vmUnifiedDiff  ## open a unified diff tab for the file (spec default,
                   ## `vcs.defaultView: "unified-diff"`)
    vmOpenFile     ## open the file itself in the editor

  VCSOpenActionKind* = enum
    ## What a click on a changed-file row resolves to.
    voaNone        ## nothing to open (no such row, or a row with no path)
    voaDiffTab     ## open/focus the unified diff tab for `target`
    voaSourceFile  ## open/focus the file itself in the editor

  VCSOpenAction* = object
    ## The decision a file-row click makes, as data.
    ##
    ## It is data rather than an effect so the decision is testable without a
    ## browser: the host (`ui/vcs.nim`) is a dispatcher over this value and
    ## owns only the GoldenLayout/Monaco side effects.
    kind*: VCSOpenActionKind
    index*: int     ## row index the click came from
    path*: string   ## file path as the row reports it
    target*: string ## diff target (`file:<path>`, `commit:<hash>:<path>`, …)
    status*: string ## diff status letter of the row ("M", "A", "D", "R", …)

  VCSDocumentScroll* = object
    ## A request to bring one file of a whole-commit document into view
    ## (VCS-Panel.md, "Whole-Commit Document", "Scrolling to a file").
    path*: string
      ## The file whose section goes to the top; "" before any request.
    serial*: int
      ## Grows with every request, so asking for the same file twice — after
      ## the reader scrolled away — is a change the view sees.

  VCSCommitPageAsk* = object
    ## Which page of the history a pane asks for: the one after the rows it
    ## shows. Two asks are equal when they were made over the same list.
    skip*: int
      ## How many rows the pane shows: the page starts after them.
    after*: string
      ## The full hash of the last of them, "" when it shows none. A page is
      ## appended only while the list still ends at this commit, so a page
      ## read for a list a reload has since replaced is dropped.

  VCSCommitPage* = object
    ## The answer to a `VCSCommitPageAsk`.
    rows*: seq[VCSCommitRow]
      ## The page's commits, newest first, their graph laid out in
      ## continuation of the rows before them. A row's graph depends only on
      ## the commits above it, so the rows already shown stay as they are.
    complete*: bool
      ## The history has no commits after this page (it came back short).

  VCSCommitPager* = object
    ## How a pane reads the next page of its history: the service
    ## `VCSVM.loadMoreCommits` asks. Desktop: `git log --skip` in the panel's
    ## repository (`ui/vcs.nim`). A pane without one (the terminal's and
    ## GPUI's, which read their history by viewport) pages nothing.
    read*: proc(ask: VCSCommitPageAsk): PlatformFuture[VCSCommitPage]
      ## Read the page `ask` names. It must change nothing: the answer may
      ## arrive for a list the pane no longer shows, or after the ViewModel
      ## ended, and is then dropped. A failed future is a failed read.
    taken*: proc(ask: VCSCommitPageAsk; page: VCSCommitPage)
      ## Optional: the ViewModel appended `page`. A host that keeps its own
      ## copy of the history follows it here; never called for a dropped
      ## answer.

  VCSVM* = ref object of ViewModel
    historyViewport*: Signal[Viewport]
      ## What the history list was given: it decides how many commits the
      ## native refresh reads (`historyCommitCount`). Written by the native
      ## history views through `setHistoryViewport` — the terminal's
      ## (`tui/host/vcs_source.reportViewport`) and GPUI's
      ## (`gpui_host.followGpuiVcsViewport`) — whenever their list's height or
      ## scroll position changes (Viewport-Driven-Loading V6). Until a view
      ## has reported, it is unmeasured and a refresh reads
      ## `VcsHistoryUnmeasured` commits. The desktop's panel pages its history
      ## itself (`ui/vcs.nim`) and does not write it.
      ##
      ## (Its setter had no caller from `0d7cf7926` until the codetracer-pm
      ## issue 2026-10-22 "the VCS history list's viewport is written by
      ## nothing", and was deleted in between as an export nothing reached.)
    historyAsked: int
      ## How many commits the last native refresh asked `git log` for; 0
      ## before the first. With `commits.len` it says whether that read was
      ## cut by the count (more history may follow) or held the whole
      ## history (`setHistoryViewport`'s answer).
    deepReviewMode*: Signal[bool]
    headerTitle*: Signal[string]
    headerIcon*: Signal[string]
    ## Summary line for the review the header describes — file count and the
    ## changeset's total +/-.  Empty in normal version-control mode, where the
    ## header describes a live working tree rather than a fixed changeset.
    statsText*: Signal[string]
    ## The commit the review's changeset belongs to, already abbreviated for
    ## display, or empty when the dataset names none — DeepReview-GUI.md §3:
    ## "The section header shows the review's file count and, when the
    ## changeset came from local git history, the commit it belongs to."
    ##
    ## Review mode only.  In normal version-control mode the Changed Files
    ## header names the *selected commit* of the history list instead, which
    ## it reads straight from `commits` / `selectedCommitIndices`.
    reviewCommit*: Signal[string]
    ## The review's selectable trace contexts, in export order.  Empty in
    ## normal version-control mode: a working tree has no recordings behind
    ## it.  DeepReview-GUI.md §6: "The selected trace context can be changed
    ## without leaving the review, from the selector in the VCS panel header".
    traceContexts*: Signal[seq[VCSTraceContextRow]]
    ## Id of the currently selected entry of ``traceContexts``.
    selectedTraceContextId*: Signal[int]
    isGitRepo*: Signal[bool]
    errorMessage*: Signal[string]
    currentBranch*: Signal[string]
    branches*: Signal[seq[string]]
    branchDropdownOpen*: Signal[bool]
    commits*: Signal[seq[VCSCommitRow]]
    ## Indices of all currently expanded commits (supports multi-select via
    ## ctrl+click / shift+click).  Empty seq means the accordion is collapsed.
    selectedCommitIndices*: Signal[seq[int]]
    ## Anchor for shift-click range selection; -1 when no anchor is set.
    lastClickedIndex*: Signal[int]
    ## Files per expanded commit: seq of (commitIndex, fileRows) pairs.
    ## Each expanded commit has its own entry so multiple accordions can show
    ## different file lists simultaneously.
    commitFilesMap*: Signal[seq[(int, seq[VCSFileRow])]]
    changedFiles*: Signal[seq[VCSFileRow]]  ## DeepReview mode file list
    workingTreeFiles*: Signal[seq[VCSFileRow]]
      ## PLAT-47 deliverable 4: the working tree's changed files — modified,
      ## added, deleted, renamed and untracked — as `git status` reports
      ## them, one row each with its state letter (`workingTreeStatusLetter`).
      ## VCS-Panel.md's normal mode "shows the working tree state of the
      ## current project"; the desktop's panel, the terminal's VCS pane and
      ## GPUI's all draw this one list.
    ## What a file click does in the docked panel.  Distinct from
    ## `unifiedDiffActive`: this one never changes what the panel *renders*.
    viewMode*: Signal[VCSViewMode]
    ## True when this panel instance IS a unified diff — a dedicated diff tab,
    ## or the inline diff of an agentic-session review.  The docked panel keeps
    ## it false so toggling the view mode never replaces its commit history.
    unifiedDiffActive*: Signal[bool]
    diffFiles*: Signal[seq[VCSDiffFileRow]]
    documentScroll*: Signal[VCSDocumentScroll]
      ## The file a whole-commit document tab was last asked to show
      ## (`requestDocumentScroll`). The view keeps that file's section at the
      ## top; a single-file tab ignores it.
    selectedHunks*: Signal[seq[(int, int)]]
    hunkToolbarVisible*: Signal[bool]
    hunkCopyFeedback*: Signal[bool]
    ## Flat ordinal of the last singly-clicked hunk header — the anchor a
    ## shift-click range extends from (VCS-Panel.md, "Hunk Selection":
    ## "Shift-click to select a range of hunks").  -1 means "no anchor yet".
    ##
    ## It lives here rather than on the host component because DR-R4 moved the
    ## whole selection model into this ViewModel: the Monaco diff tab is a
    ## dispatcher over `selectHunk` and owns no selection state of its own.
    lastHunkClickOrdinal*: Signal[int]
    ## True once this panel has *entered* a review — that is, once the
    ## review-entry routine has focused the review's panels and opened its
    ## first modified file for it.
    ##
    ## `codetracer-specs/GUI/Layout-And-Navigation/Layout-System.md`,
    ## "DeepReview and the Layout", obligation 3: "re-entering a review on a
    ## layout persisted from an earlier review session must not accumulate
    ## duplicate tabs or re-focus over a selection the user has since changed
    ## within the same session."  Every launch path re-runs review entry
    ## whenever its data is re-synced (the agentic launcher re-syncs on every
    ## product-panel sync; `tryInitLayout` re-runs on every layout mount), so
    ## the "do this once" half of the routine needs a memory.
    ##
    ## It lives on the ViewModel rather than as a module-level `var` in the
    ## host (where DR-R1 first put it) for two reasons: a global cannot be
    ## reset between headless tests and cannot distinguish two panels, and the
    ## idempotence obligation is only assertable at all if the flag is
    ## reachable from a headless test.
    reviewEntered*: Signal[bool]
    historyComplete*: Signal[bool]
      ## The repository has no commits after ``commits``: the last page read
      ## came back short. Nothing more is read until the list is replaced.
    loadingMore*: Memo[bool]
      ## A page of history is being read (``loadMoreCommits``): derived from
      ## the read's action, true from the ask until its answer is applied or
      ## dropped, or its read fails.
    pager: VCSCommitPager
    commitPages: Action[VCSCommitPageAsk, VCSCommitPage]
      ## Reads the page an ask names. One read at a time; an ask made while
      ## one runs joins the one waiting run (``WhenBusy.coalesce``), which
      ## reads only if the list has not moved past its ask by then.

    fileCount*: Memo[int]
    selectedHunkCount*: Memo[int]

proc `==`*(a, b: VCSGraphCell): bool {.noSideEffect.} =
  a.kind == b.kind and a.colorIdx == b.colorIdx

proc `==`*(a, b: VCSGraphConnector): bool {.noSideEffect.} =
  a.fromLane == b.fromLane and a.toLane == b.toLane and a.colorIdx == b.colorIdx and
    a.isTop == b.isTop

proc `==`*(a, b: VCSCommitRow): bool {.noSideEffect.} =
  a.hash == b.hash and a.message == b.message and
    a.relativeTime == b.relativeTime and a.date == b.date and
    a.author == b.author and a.fullHash == b.fullHash and
    a.graphCells == b.graphCells and
    a.dotLane == b.dotLane and a.connectors == b.connectors and
    a.dotStartsLane == b.dotStartsLane and a.dotEndsLane == b.dotEndsLane and
    a.parents == b.parents

proc `==`*(a, b: VCSFileRow): bool {.noSideEffect.} =
  a.status == b.status and a.path == b.path and
    a.baseName == b.baseName and a.additions == b.additions and
    a.deletions == b.deletions and a.coverageText == b.coverageText and
    a.selected == b.selected

proc `==`*(a, b: VCSDiffLineRow): bool {.noSideEffect.} =
  a.lineType == b.lineType and a.content == b.content and
    a.oldLine == b.oldLine and a.newLine == b.newLine

proc diffLineText*(lineType, content: string): string {.noSideEffect.} =
  ## The **file's own text** for one diff line, with the unified-diff marker
  ## removed if the data source attached one.
  ##
  ## The two producers disagree, and have since before the Monaco port:
  ##
  ## * ``ui/git_cli.parseGitDiffHunks`` strips the marker (``rawLine[1 .. ^1]``)
  ##   for every kind;
  ## * the materialized collector
  ##   (``db-backend/src/deepreview/unified_diff.rs``) keeps it for added and
  ##   removed lines and strips it for context lines — "the sample dataset
  ##   shows added/removed lines keeping their marker", as its own comment
  ##   says.
  ##
  ## ``ct/agent_cli.unifiedDiffLine`` already resolves the same disagreement in
  ## the *other* direction, and states the convention: "Collectors write
  ## added/removed content with its marker already attached and context content
  ## without one, so the marker is added only where it is missing."  This is
  ## exactly its inverse, so a round trip through the two is the identity, and
  ## the residual ambiguity (a file line whose own first character is ``+`` on
  ## an added line) is the same ambiguity that function already accepts.
  ##
  ## UD-1 is what forced this to be stated once rather than tolerated twice: a
  ## real Monaco diff editor owns *both sides* of the text and computes the
  ## word-level marking itself, so a stray ``+`` in the model is not a cosmetic
  ## blemish — it is a character that differs on every changed line, and it
  ## would be marked as the change.
  case lineType
  of "added", "add":
    if content.len > 0 and content[0] == '+': content[1 .. ^1] else: content
  of "removed", "delete", "deleted":
    if content.len > 0 and content[0] == '-': content[1 .. ^1] else: content
  else:
    content

proc diffLineText*(line: VCSDiffLineRow): string {.noSideEffect.} =
  diffLineText(line.lineType, line.content)

proc `==`*(a, b: VCSHunkRow): bool {.noSideEffect.} =
  a.oldStart == b.oldStart and a.oldCount == b.oldCount and
    a.newStart == b.newStart and a.newCount == b.newCount and
    a.selected == b.selected and a.lines == b.lines

proc `==`*(a, b: VCSDiffFileRow): bool {.noSideEffect.} =
  a.fileIndex == b.fileIndex and a.status == b.status and
    a.path == b.path and a.additions == b.additions and
    a.deletions == b.deletions and a.hunks == b.hunks and
    a.sourceLines == b.sourceLines

proc `==`*(a, b: VCSTraceContextRow): bool {.noSideEffect.} =
  a.id == b.id and a.label == b.label and a.recordingId == b.recordingId

proc `==`*(a, b: VCSOpenAction): bool {.noSideEffect.} =
  a.kind == b.kind and a.index == b.index and a.path == b.path and
    a.target == b.target and a.status == b.status

proc isDeletedStatus*(status: string): bool {.noSideEffect.} =
  ## True for the diff statuses that mean "this path is gone from the new
  ## tree".  Git reports the letter; the DeepReview export and some of the
  ## panel's own helpers use the spelled-out word, so both are accepted.
  status == "D" or status == "deleted"

proc documentKey*(action: VCSOpenAction): string {.noSideEffect.} =
  ## The identity of the editor document this action asks for.
  ##
  ## It is what makes "opening a file that is already open focuses the
  ## existing tab" work: the host keys diff tabs by `diff:<target>`
  ## (`Component.independentTabPath`, matched in `utils.openLayoutTab`) and
  ## source tabs by the editor tab path (matched in `utils.openTab`), so two
  ## clicks on one row must produce one key.
  case action.kind
  of voaNone: ""
  of voaDiffTab: "diff:" & action.target
  of voaSourceFile: action.path

proc openActionFor*(vm: VCSVM; index: int; path, target, status: string):
    VCSOpenAction =
  ## Resolve what clicking a changed-file row does.  Pure: no signals are
  ## written, nothing is opened.
  ##
  ## This is the single decision point for both normal version control and
  ## DeepReview mode — DeepReview-GUI.md §3: "clicking a file opens it in the
  ## editor, in the representation the view mode toggle currently selects …
  ## it works identically in normal VCS mode and in DeepReview mode".
  ##
  ## Deleted files are the one case the two specs are silent about, and
  ## DR-R1 decides it here: a file with status `D` has no content in the new
  ## tree, so it always resolves to the diff tab that shows the removal,
  ## never to an "open file" for a path that no longer exists.
  if path.len == 0 and target.len == 0:
    return VCSOpenAction(kind: voaNone, index: index)
  let diffTarget = if target.len > 0: target else: "file:" & path
  let wantsSource = vm.viewMode.val == vmOpenFile and not isDeletedStatus(status)
  VCSOpenAction(
    kind: if wantsSource: voaSourceFile else: voaDiffTab,
    index: index,
    path: path,
    target: diffTarget,
    status: status)

proc openActionForRow*(vm: VCSVM; index: int): VCSOpenAction =
  ## `openActionFor` for a row of the panel's own changed-files list — the
  ## list DeepReview mode renders, and the one the review-entry step walks.
  let rows = vm.changedFiles.val
  if index < 0 or index >= rows.len:
    return VCSOpenAction(kind: voaNone, index: index)
  let row = rows[index]
  vm.openActionFor(index, row.path, "file:" & row.path, row.status)

proc reviewStatsText*(files: openArray[VCSFileRow]): string {.noSideEffect.} =
  ## The review summary the VCS panel header shows next to the session title
  ## — DeepReview-GUI.md §2, "Session title / stats → The VCS panel header".
  ##
  ## Only what a review dataset actually carries is summarised: the number of
  ## changed files and the changeset's total added/removed line counts, both
  ## of which come from ``DeepReviewData.files[].diff``.
  ##
  ## Coverage and test results deliberately do NOT appear here.  Test results
  ## because ``DeepReviewData`` carries no test-results field at all, so a
  ## "tests 0/0" stat would be invented rather than reported.  Coverage
  ## because it is per-file and already rendered per file, as the
  ## ``coverageText`` badge on each Changed Files row; AA-1 deleted the Agent
  ## Activity roll-up that used to show the changeset aggregate, and nothing
  ## has needed it since.  ``ReviewDataset`` still carries the numbers if a
  ## later milestone decides the header is the right home for them.
  if files.len == 0:
    return ""
  var additions = 0
  var deletions = 0
  for file in files:
    additions += file.additions
    deletions += file.deletions
  result = $files.len & (if files.len == 1: " file" else: " files")
  if additions > 0 or deletions > 0:
    result.add(" +" & $additions & " -" & $deletions)

proc resolveTraceContextId*(contexts: openArray[VCSTraceContextRow];
                            wanted: int): int {.noSideEffect.} =
  ## The trace context that should be selected given a caller's preference.
  ##
  ## ``wanted`` is honoured when it names one of ``contexts``; otherwise the
  ## first context wins, because "the first entry is selected by default"
  ## (``DeepReviewTraceContext``'s own contract).  A review with no contexts
  ## resolves to 0, which no option carries, so nothing renders as selected.
  for ctx in contexts:
    if ctx.id == wanted:
      return wanted
  if contexts.len > 0: contexts[0].id else: 0

proc setDeepReviewMode*(vm: VCSVM; active: bool) =
  vm.deepReviewMode.val = active

proc setHeader*(vm: VCSVM; title: string; icon = "\239\132\166";
                statsText = ""; reviewCommit = "") =
  ## ``statsText`` mirrors ``DeepReviewVM.setHeader``'s third argument, and
  ## ``reviewCommit`` its second.  Both default to empty so the normal
  ## version-control callers clear them: neither the review summary nor the
  ## reviewed commit must survive into a live working-tree session.
  vm.headerTitle.val = title
  vm.headerIcon.val = icon
  vm.statsText.val = statsText
  vm.reviewCommit.val = reviewCommit

proc setTraceContexts*(vm: VCSVM;
                       contexts: openArray[VCSTraceContextRow]) =
  vm.traceContexts.val = @contexts

proc setSelectedTraceContextId*(vm: VCSVM; id: int) =
  vm.selectedTraceContextId.val = id

proc currentTraceContextId*(vm: VCSVM): int =
  ## Reader for `selectedTraceContextId`, so hosts that do not import IsoNim's
  ## signal accessors (`ui/vcs.nim` is one) can mirror the review-wide
  ## selection onto `Data` without reaching into the signal.
  vm.selectedTraceContextId.val

proc hasTraceContextChoice*(vm: VCSVM): bool =
  ## Whether the header should offer the trace-context selector at all.
  ##
  ## Review mode only — the control has no meaning for a working tree — and
  ## only when there is something to choose between: a review that declares a
  ## single context would render a dropdown whose every option is the current
  ## one.
  vm.deepReviewMode.val and vm.traceContexts.val.len >= 2

proc setGitRepoState*(vm: VCSVM; isRepo: bool; errorMessage = "") =
  vm.isGitRepo.val = isRepo
  vm.errorMessage.val = errorMessage

proc setBranchState*(vm: VCSVM; current: string; branches: openArray[string];
                     dropdownOpen: bool) =
  vm.currentBranch.val = current
  vm.branches.val = @branches
  vm.branchDropdownOpen.val = dropdownOpen

proc setCommits*(vm: VCSVM; commits: openArray[VCSCommitRow];
                 selectedIndices: openArray[int];
                 lastClicked: int = -1; complete = false) =
  ## Update the commit list and multi-select state.
  ## ``selectedIndices`` is the set of expanded commit indices; out-of-range
  ## values are silently dropped so callers don't need to clamp manually.
  ## ``complete`` says the repository has no commits after ``commits``
  ## (``historyComplete``); a list that may continue leaves it false.
  vm.commits.val = @commits
  vm.historyComplete.val = complete
  var clamped: seq[int] = @[]
  for idx in selectedIndices:
    if idx >= 0 and idx < commits.len:
      clamped.add(idx)
  vm.selectedCommitIndices.val = clamped
  vm.lastClickedIndex.val = lastClicked

proc setCommitFiles*(vm: VCSVM; commitIndex: int;
                     files: openArray[VCSFileRow]) =
  ## Insert or update the file list for a single expanded commit in the map.
  var newMap = vm.commitFilesMap.val
  for i, pair in newMap:
    if pair[0] == commitIndex:
      newMap[i] = (commitIndex, @files)
      vm.commitFilesMap.val = newMap
      return
  newMap.add((commitIndex, @files))
  vm.commitFilesMap.val = newMap

proc removeCommitFiles*(vm: VCSVM; commitIndex: int) =
  ## Remove the file list for a commit that is no longer expanded.
  var newMap: seq[(int, seq[VCSFileRow])] = @[]
  for pair in vm.commitFilesMap.val:
    if pair[0] != commitIndex:
      newMap.add(pair)
  vm.commitFilesMap.val = newMap

proc syncCommitFilesMap*(vm: VCSVM;
                         entries: openArray[(int, seq[VCSFileRow])]) =
  ## Replace the entire commitFilesMap with the provided entries.
  ## Called by syncLegacyVCSIntoVM to push the full per-commit file cache.
  vm.commitFilesMap.val = @entries

proc setWorkingTreeFiles*(vm: VCSVM; files: openArray[VCSFileRow]) =
  vm.workingTreeFiles.val = @files

proc setNoProjectFolder*(vm: VCSVM) =
  ## The session has NO project folder (Welcome screen → New File), so there
  ## is no repository to show: the panel shows the "No project folder is
  ## open." absence — the one the Test Results and Constraints panes show for
  ## the same session — and nothing else.
  ##
  ## Every repository-derived value is cleared rather than left as it was:
  ## a panel that showed a project before (another tab of the window, or a
  ## folder this window had open) must not keep its branch, history or
  ## changes on screen beside a sentence saying there is no project.
  ##
  ## Callers must not ask git anything for such a session. An empty working
  ## directory is not "no repository" to git: every platform reads it as the
  ## process's own directory, which is how the panel used to draw the
  ## history of whatever repository the app had been launched from.
  vm.setDeepReviewMode(false)
  vm.setHeader("")
  vm.setGitRepoState(false, NoProjectFolderText)
  vm.setBranchState("", [], false)
  vm.setCommits([], [])
  vm.syncCommitFilesMap([])
  vm.setWorkingTreeFiles([])
  vm.changedFiles.val = @[]

func workingTreeStatusLetter*(change: platform_vcs.VcsFileChange): string =
  ## The one letter a file's working-tree state is shown with, as git's short
  ## status and VCS-Panel.md spell them: `M` modified, `A` added, `D`
  ## deleted, `R` renamed, `C` copied, `U` unmerged, and `?` untracked (git's
  ## own `??`, one character). A staged state wins over an unstaged one: a
  ## file added to the index and then edited is still new to the repository.
  func letter(s: platform_vcs.VcsFileStatus): string =
    case s
    of vfsModified: "M"
    of vfsAdded: "A"
    of vfsDeleted: "D"
    of vfsRenamed: "R"
    of vfsCopied: "C"
    of vfsConflicted: "U"
    of vfsUntracked: "?"
    of vfsIgnored: "!"
    of vfsUnmodified: ""
  if change.workingTreeStatus == vfsUntracked:
    return "?"
  let staged = letter(change.indexStatus)
  if staged.len > 0: staged else: letter(change.workingTreeStatus)

func workingTreeRowsOf*(status: platform_vcs.VcsStatus): seq[VCSFileRow] =
  ## `status`'s changed files as the panel's rows, in git's order.
  for change in status.changes:
    let letter = workingTreeStatusLetter(change)
    if letter.len == 0:
      continue
    var base = change.path
    let slash = base.rfind('/')
    if slash >= 0: base = base[slash + 1 .. ^1]
    result.add VCSFileRow(status: letter, path: change.path, baseName: base)

proc applyWorkingTreeStatus*(vm: VCSVM; status: platform_vcs.VcsStatus) =
  ## A live working tree's state into the panel: it is a repository, its
  ## branch (the header names it, as the desktop's does) and its changed
  ## files.
  vm.setDeepReviewMode(false)
  vm.setGitRepoState(true)
  let branch = if status.detached: "(detached)" else: status.branch
  vm.setHeader(branch)
  vm.setBranchState(branch, [branch], false)
  vm.setWorkingTreeFiles(workingTreeRowsOf(status))

const
  VcsHistoryUnmeasured* = 50
    ## The commits a history list reads before its pane has reported a size —
    ## the view binding's fallback (Viewport-Driven-Loading V2). Once it has,
    ## the count follows the pane (`historyCommitCount`).

func historyCommitCount*(v: Viewport): int =
  ## How many commits the history reads for a list showing `v`: every row up
  ## to the last visible one, plus `LeadRows` below it. The log is read from
  ## the newest commit, so the count grows as the reader scrolls down.
  if not v.measured: VcsHistoryUnmeasured
  else: max(0, v.firstRow) + v.rows + LeadRows

proc setHistoryViewport*(vm: VCSVM; v: Viewport): bool =
  ## The size and scroll position the history list was given
  ## (Viewport-Driven-Loading V1, V6): `rows` the rows the pane gives the
  ## list, `firstRow` the commits above the first row it shows. The next
  ## refresh reads `historyCommitCount(v)` commits.
  ##
  ## ANSWERS WHETHER THE LIST NOW REACHES THE END OF WHAT WAS READ — the
  ## native Load More: the rows `v` shows from `firstRow` on reach the count
  ## the last refresh asked for, and that refresh got all it asked for (so
  ## more history may follow). The view then re-reads at once rather than
  ## leaving the reader at the end of the old read until the periodic
  ## refresh. `rows` also holds the captions and an opened commit's files,
  ## so the answer can come a few rows early, never late.
  ##
  ## Not "the count `v` calls for grew": that count carries the lead, so it
  ## grows with every step down the list, and each step would re-run `git`
  ## synchronously on a native front-end's loop — a wheel turned through the
  ## history would re-read it per notch. Reaching the end re-reads once per
  ## lead (`LeadRows` commits) scrolled.
  ##
  ## A read that got fewer commits than it asked for held the whole history,
  ## so nothing more is asked for at its end; a smaller viewport is not
  ## urgent either — the next periodic refresh reads the smaller count.
  if vm.isNil:
    return false
  vm.historyViewport.val = v
  vm.historyAsked > 0 and vm.commits.val.len >= vm.historyAsked and
    max(0, v.firstRow) + v.rows >= vm.historyAsked

func sameHistoryDeeper(previous, rows: openArray[VCSCommitRow]): bool =
  ## Whether `rows` is the history `previous` was, read to a different depth:
  ## one of the two lists is a prefix of the other, commit for commit. The
  ## log is read from the newest commit, so a read that only asked for more
  ## (or fewer) commits differs from the last one exactly like this.
  let n = min(previous.len, rows.len)
  for i in 0 ..< n:
    if previous[i].fullHash != rows[i].fullHash:
      return false
  true

type
  VcsRefreshRead* = object
    ## What one refresh read from the repository: plain values, no futures and
    ## no closures, so the read can run away from the input loop
    ## (`vcs_refresh_worker`) and be applied on it (`applyRefreshRead`).
    directory*: string
    commitCount*: int
      ## How many commits the log was asked for.
    repository*: bool
      ## Whether `directory` is inside a git working tree.
    status*: PlatformOutcome[platform_vcs.VcsStatus]
      ## Read only for a repository.
    log*: PlatformOutcome[seq[platform_vcs.VcsCommit]]
      ## Read only when the status was.

proc wantedCommitCount*(vm: VCSVM; commitCount = -1): int =
  ## `commitCount` when a caller names one, else what the history list's
  ## viewport calls for (`historyCommitCount`).
  if commitCount > 0: commitCount
  else: historyCommitCount(vm.historyViewport.val)

proc readRepository*(facade: platform_vcs.VcsFacade; directory: string;
                     commitCount: int): VcsRefreshRead =
  ## The read half of `refreshFromFacade`, through the facade.
  ##
  ## Settled synchronously (`awaitSync`): the native instantiation's git is a
  ## synchronous subprocess, so there is nothing to wait for; a facade that
  ## cannot settle here reports "not a repository" rather than a stale list.
  result = VcsRefreshRead(directory: directory, commitCount: commitCount)
  if facade.isNil or directory.len == 0:
    return
  let isRepo = awaitSync(facade.isRepository(directory))
  if not isRepo.ok and isRepo.error.kind == pkNotSupported:
    # Whether there is a repository is not known: the pane shows why.
    result.repository = true
    result.status = failed[platform_vcs.VcsStatus](pkNotSupported, isRepo.error.message)
    return
  result.repository = isRepo.ok and isRepo.value
  if not result.repository:
    return
  result.status = awaitSync(facade.status(directory))
  if not result.status.ok:
    return
  result.log = awaitSync(facade.log(directory, commitCount, ""))

proc applyRefreshRead*(vm: VCSVM; read: VcsRefreshRead) =
  ## The apply half: fill the panel from what `read` found.
  if vm.isNil:
    return
  # NO DIRECTORY IS NO PROJECT FOLDER, and git is not asked. An empty
  # directory would reach the facade as "the platform's default" — the
  # process's working directory — and the pane would show that repository
  # instead of the absence (codetracer-pm issue 2026-10-21, "...its VCS pane
  # shows the launch directory's repository"). The native hosts already
  # treat "" this way on refresh (`gpui_host.refreshGpuiVcs`).
  if read.directory.len == 0:
    vm.setNoProjectFolder()
    return
  if not read.repository:
    vm.setGitRepoState(false, "Not a git repository")
    vm.setWorkingTreeFiles([])
    vm.setCommits([], [])
    return
  if not read.status.ok:
    vm.setGitRepoState(false,
      if read.status.error.kind == pkNotSupported: read.status.error.message
      else: $read.status.error)
    return
  vm.applyWorkingTreeStatus(read.status.value)
  var rows: seq[VCSCommitRow] = @[]
  if read.log.ok:
    vm.historyAsked = read.commitCount
    for c in read.log.value:
      rows.add VCSCommitRow(hash: c.shortId, message: c.subject,
                            author: c.authorName, fullHash: c.id, dotLane: -1)
  else:
    # Nothing was read: no claim about how deep the history goes.
    vm.historyAsked = 0
  # PLAT-50: A REFRESH KEEPS THE OPEN COMMIT while the history is the same
  # history (the periodic refresh used to close it every few seconds) — and
  # (V6) while it is the same history read deeper or shallower, which is
  # what a list growing as the reader scrolls, or shrinking with its pane,
  # produces. An open commit the shallower read no longer lists closes, and
  # its files go with it.
  let previous = vm.commits.val
  if previous.len > 0 and sameHistoryDeeper(previous, rows):
    if previous.len > rows.len:
      var kept: seq[(int, seq[VCSFileRow])] = @[]
      for entry in vm.commitFilesMap.val:
        if entry[0] < rows.len:
          kept.add entry
      vm.syncCommitFilesMap(kept)
    vm.setCommits(rows, vm.selectedCommitIndices.val,
                  (if vm.lastClickedIndex.val < rows.len:
                     vm.lastClickedIndex.val else: -1))
  else:
    vm.setCommits(rows, [])
    vm.syncCommitFilesMap([])


proc refreshFromFacade*(vm: VCSVM; facade: platform_vcs.VcsFacade;
                        directory: string; commitCount = -1) =
  ## `commitCount` -1 (the default) reads what the history list's viewport
  ## calls for (`historyCommitCount`); a caller may name a count instead.
  ## Fill the panel for `directory` through the VCS facade — what a native
  ## front-end (the terminal, GPUI) calls, with the platform's own `git`. The
  ## desktop fills the same ViewModel from `ui/vcs.nim`, which runs the same
  ## `git status --porcelain=v2 --branch` and reads it with the same
  ## `parsePorcelainV2`.
  ##
  ## SYNCHRONOUS: the caller waits for git. A front-end's input loop reads the
  ## repository away from itself instead (`vcs_refresh_worker`), and applies
  ## the read with `applyRefreshRead`.
  if vm.isNil or facade.isNil:
    return
  vm.applyRefreshRead(readRepository(facade, directory,
                                     vm.wantedCommitCount(commitCount)))

proc workingStateKey*(vm: VCSVM): string =
  ## Everything a native VCS pane draws from this ViewModel — repository or
  ## not and why, the branch, the working tree's rows and the history — as
  ## one comparable value, so a periodic refresh redraws only when the
  ## repository actually moved (the desktop compares `git status` / `git log`
  ## snapshots for the same reason).
  if vm.isNil:
    return ""
  result = $vm.isGitRepo.val & "\x1f" & vm.errorMessage.val & "\x1f" &
           vm.currentBranch.val
  for f in vm.workingTreeFiles.val:
    result.add "\x1e" & f.status & " " & f.path
  for c in vm.commits.val:
    result.add "\x1d" & c.fullHash & " " & c.message

proc setChangedFiles*(vm: VCSVM; files: openArray[VCSFileRow]) =
  vm.changedFiles.val = @files

proc setViewMode*(vm: VCSVM; mode: VCSViewMode) =
  vm.viewMode.val = mode

proc setUnifiedDiff*(vm: VCSVM; active: bool;
                     files: openArray[VCSDiffFileRow]) =
  vm.unifiedDiffActive.val = active
  vm.diffFiles.val = @files

proc isDiffDocument*(vm: VCSVM): bool =
  ## True when this diff tab shows several files, as a whole-commit document
  ## of per-file sections (VCS-Panel.md, "Whole-Commit Document"); false for
  ## a single-file tab, whose target resolved to one file.
  vm.diffFiles.val.len > 1

proc requestDocumentScroll*(vm: VCSVM; path: string) =
  ## Ask a whole-commit document to bring `path`'s section to the top: what
  ## a click on a file under an expanded commit does when the commit's
  ## document is the click's target. A path the document does not show (a
  ## file with no hunks) is still recorded; the view scrolls nowhere for it.
  let previous = vm.documentScroll.val
  vm.documentScroll.val = VCSDocumentScroll(path: path,
                                            serial: previous.serial + 1)

proc setHunkState*(vm: VCSVM; selected: openArray[(int, int)];
                   toolbarVisible: bool; copyFeedback: bool) =
  vm.selectedHunks.val = @selected
  vm.hunkToolbarVisible.val = toolbarVisible
  vm.hunkCopyFeedback.val = copyFeedback

proc nextCommitPageAsk(vm: VCSVM): VCSCommitPageAsk =
  ## The ask for the page after the rows the pane shows now.
  let shown = vm.commits.val
  VCSCommitPageAsk(skip: shown.len,
                   after: (if shown.len > 0: shown[^1].fullHash else: ""))

proc wantsCommitPage(vm: VCSVM; ask: VCSCommitPageAsk): bool =
  ## The domain rule of paging: a page is read, and its answer appended, only
  ## for a pane that can read one, in a repository whose history is not
  ## complete, and while the list is still the one ``ask`` was made over.
  not vm.pager.read.isNil and vm.isGitRepo.val and
    not vm.historyComplete.val and ask == vm.nextCommitPageAsk()

proc loadMoreCommits*(vm: VCSVM) =
  ## Ask for the page of history after the rows shown (the module
  ## documentation, "Infinite scroll"). Does nothing when the pane has no
  ## pager, is not in a repository or shows the whole history: the scroll
  ## sentinel that calls this fires again every time the list is rebuilt, so
  ## it is this procedure's job, not the sentinel's, to be a no-op then.
  let ask = vm.nextCommitPageAsk()
  if vm.wantsCommitPage(ask):
    discard vm.commitPages.call(ask)

# ---------------------------------------------------------------------------
# Hunk editor (VCS-Panel.md, "Hunk Editor")
# ---------------------------------------------------------------------------
#
# The whole selection model lives here, in pure code over ``VCSDiffFileRow``.
#
# Until DR-R4 it lived in ``ui/vcs.nim`` over the raw ``DeepReviewData`` of a
# DOM-rendered diff panel, which made it unreachable without a browser and tied
# it to one renderer.  The Monaco diff tab is a dispatcher over ``selectHunk``
# and ``buildPatchFromSelectedHunks``; it holds no selection state of its own,
# so there is exactly one model and the hunk editor survives the port
# (DeepReview-GUI.md §4.5: "the hunk editor is a *constraint on the diff tab,
# not an optional extra*").
#
# ``VCSDiffFileRow.fileIndex`` — not the row's position in ``diffFiles`` — is
# the file identity a selection pair names, because the row list omits files
# that carry no hunks.  Every lookup below goes through it.

proc fileRowByIndex*(files: openArray[VCSDiffFileRow]; fileIndex: int): int =
  ## Position in ``files`` of the row whose ``fileIndex`` is ``fileIndex``,
  ## or -1.
  for i, file in files:
    if file.fileIndex == fileIndex:
      return i
  -1

proc flatHunkOrdinal*(files: openArray[VCSDiffFileRow];
                      fileIndex, hunkIndex: int): int {.noSideEffect.} =
  ## Position of a (fileIndex, hunkIndex) pair in the flat sequence of every
  ## hunk in the document, counting files in render order.  Shift-click ranges
  ## are expressed in these ordinals because a range can span files.
  result = 0
  for file in files:
    if file.fileIndex == fileIndex:
      return result + hunkIndex
    result += file.hunks.len

proc hunkPairFromOrdinal*(files: openArray[VCSDiffFileRow]; ordinal: int):
    (int, int) {.noSideEffect.} =
  ## Inverse of ``flatHunkOrdinal``.  Returns (-1, -1) when the ordinal names
  ## no hunk, so a caller walking a range can skip rather than invent a pair;
  ## the DOM implementation returned (0, 0) there, which named a real hunk.
  if ordinal < 0:
    return (-1, -1)
  var remaining = ordinal
  for file in files:
    if remaining < file.hunks.len:
      return (file.fileIndex, remaining)
    remaining -= file.hunks.len
  (-1, -1)

proc isHunkSelected*(vm: VCSVM; fileIndex, hunkIndex: int): bool =
  for pair in vm.selectedHunks.val:
    if pair[0] == fileIndex and pair[1] == hunkIndex:
      return true
  false

proc clearHunkSelection*(vm: VCSVM) =
  vm.selectedHunks.val = @[]
  vm.hunkToolbarVisible.val = false

proc toggleHunkSelection*(vm: VCSVM; fileIndex, hunkIndex: int) =
  ## VCS-Panel.md, "Hunk Selection": "Ctrl-click to toggle individual hunk
  ## selection".
  var selected = vm.selectedHunks.val
  var found = -1
  for i in 0 ..< selected.len:
    if selected[i][0] == fileIndex and selected[i][1] == hunkIndex:
      found = i
      break
  if found >= 0:
    selected.delete(found)
  else:
    selected.add((fileIndex, hunkIndex))
  vm.selectedHunks.val = selected
  vm.hunkToolbarVisible.val = selected.len > 0

proc selectHunkRange*(vm: VCSVM; fromOrdinal, toOrdinal: int) =
  ## VCS-Panel.md, "Hunk Selection": "Shift-click to select a range of hunks".
  ## Additive, like the DOM implementation: an existing selection is extended
  ## rather than replaced.
  let files = vm.diffFiles.val
  let lo = min(fromOrdinal, toOrdinal)
  let hi = max(fromOrdinal, toOrdinal)
  var selected = vm.selectedHunks.val
  for ordinal in lo .. hi:
    let pair = hunkPairFromOrdinal(files, ordinal)
    if pair[0] < 0:
      continue
    if not vm.isHunkSelected(pair[0], pair[1]) and pair notin selected:
      selected.add(pair)
  vm.selectedHunks.val = selected
  vm.hunkToolbarVisible.val = selected.len > 0

proc selectHunk*(vm: VCSVM; fileIndex, hunkIndex: int;
                 shiftKey = false; ctrlKey = false) =
  ## The single entry point a diff surface calls when a hunk header is clicked.
  ##
  ## VCS-Panel.md, "Hunk Selection": "Click a hunk header to select it.
  ## Shift-click to select a range of hunks. Ctrl-click to toggle individual
  ## hunk selection."  A plain click on the sole selected hunk deselects it,
  ## which is what makes a click a toggle for a single-hunk selection.
  let files = vm.diffFiles.val
  let ordinal = flatHunkOrdinal(files, fileIndex, hunkIndex)
  if shiftKey and vm.lastHunkClickOrdinal.val >= 0:
    vm.selectHunkRange(vm.lastHunkClickOrdinal.val, ordinal)
  elif ctrlKey:
    vm.toggleHunkSelection(fileIndex, hunkIndex)
  else:
    if vm.selectedHunks.val.len == 1 and vm.isHunkSelected(fileIndex, hunkIndex):
      vm.clearHunkSelection()
    else:
      vm.clearHunkSelection()
      vm.selectedHunks.val = @[(fileIndex, hunkIndex)]
      vm.hunkToolbarVisible.val = true
  vm.lastHunkClickOrdinal.val = ordinal

proc setHunkCopyFeedback*(vm: VCSVM; copied: bool) =
  vm.hunkCopyFeedback.val = copied

proc mutatingHunkOpsEnabled*(vm: VCSVM): bool =
  ## Whether the hunk operations that *change* the repository (stage/unstage,
  ## discard, move to commit) may be offered.
  ##
  ## VCS-Panel.md, "DeepReview Mode": "Commit operations: Disabled (read-only
  ## view)" — a review's changeset is immutable, and the repository the review
  ## describes need not even be the one the process was started in.
  ##
  ## This is deliberately NOT consulted by the diff renderer.  VCS-Panel.md,
  ## "Unified Diff View (Shared)": "The diff rendering code does NOT check
  ## which mode is active — it simply renders whatever data is provided."  The
  ## mode question belongs to the toolbar's *operations*, not to how a line is
  ## drawn.
  not vm.deepReviewMode.val

proc buildPatchFromSelectedHunks*(vm: VCSVM): string =
  ## The selected hunks as a unified diff patch — VCS-Panel.md, "Hunk
  ## Operations": "Copy — copy selected hunks to clipboard (as patch format)".
  ##
  ## Byte-for-byte the output of the pre-DR-R4 implementation in
  ## ``ui/vcs.nim``: files are grouped in order of first appearance in the
  ## selection, each group emits the three ``diff --git`` / ``---`` / ``+++``
  ## header lines, hunks follow in selection order with an ``@@`` header and
  ## one ``+`` / ``-`` / space-prefixed line each, and the whole thing is
  ## newline-joined with a trailing newline.  The golden in
  ## ``src/tests/gui/tests/vcs/vcs_vm_test.nim`` pins it.
  ##
  ## One deliberate difference, in a case the old code could only reach with a
  ## corrupt selection: when *no* selected pair names a file that is present,
  ## the old version returned a lone "\n" (an empty patch that the caller then
  ## copied to the clipboard).  This one returns "", so there is nothing to
  ## copy.
  let files = vm.diffFiles.val
  let selected = vm.selectedHunks.val
  if selected.len == 0:
    return ""

  # Group selected hunks by file index, preserving order of first appearance.
  var fileHunks: seq[(int, seq[int])] = @[]
  for pair in selected:
    let fi = pair[0]
    let hi = pair[1]
    var found = false
    for j in 0 ..< fileHunks.len:
      if fileHunks[j][0] == fi:
        fileHunks[j][1].add(hi)
        found = true
        break
    if not found:
      fileHunks.add((fi, @[hi]))

  var parts: seq[string] = @[]
  for entry in fileHunks:
    let rowIndex = fileRowByIndex(files, entry[0])
    if rowIndex < 0:
      continue
    let file = files[rowIndex]
    let path = file.path

    parts.add("diff --git a/" & path & " b/" & path)
    parts.add("--- a/" & path)
    parts.add("+++ b/" & path)

    for hi in entry[1]:
      if hi < 0 or hi >= file.hunks.len:
        continue
      let hunk = file.hunks[hi]
      parts.add("@@ -" & $hunk.oldStart & "," & $hunk.oldCount &
                " +" & $hunk.newStart & "," & $hunk.newCount & " @@")
      for line in hunk.lines:
        let prefix =
          case line.lineType
          of "added": "+"
          of "removed": "-"
          else: " "
        # `diffLineText` first: a review's rows carry the marker already, so
        # concatenating the prefix onto the raw content emitted `++foo` and
        # `--foo` — a patch git refuses. Rows parsed from `git diff` are
        # unaffected, which is why the goldens below did not catch it.
        parts.add(prefix & diffLineText(line))

  if parts.len == 0:
    return ""
  result = parts.join("\n") & "\n"

proc clearPanel*(vm: VCSVM) =
  vm.deepReviewMode.val = false
  vm.headerTitle.val = ""
  vm.headerIcon.val = "\239\132\166"
  vm.statsText.val = ""
  vm.reviewCommit.val = ""
  vm.traceContexts.val = @[]
  vm.selectedTraceContextId.val = 0
  vm.isGitRepo.val = false
  vm.errorMessage.val = ""
  vm.currentBranch.val = ""
  vm.branches.val = @[]
  vm.branchDropdownOpen.val = false
  vm.commits.val = @[]
  vm.selectedCommitIndices.val = @[]
  vm.lastClickedIndex.val = -1
  vm.commitFilesMap.val = @[]
  vm.changedFiles.val = @[]
  vm.workingTreeFiles.val = @[]
  vm.viewMode.val = vmUnifiedDiff
  vm.unifiedDiffActive.val = false
  vm.diffFiles.val = @[]
  vm.selectedHunks.val = @[]
  vm.hunkToolbarVisible.val = false
  vm.hunkCopyFeedback.val = false
  vm.lastHunkClickOrdinal.val = -1
  # A cleared panel is no longer in a review, so the next review that starts
  # on it must open its first file again.
  vm.reviewEntered.val = false
  vm.historyComplete.val = false

proc createVCSVM*(pager = VCSCommitPager()): VCSVM =
  ## A VCS pane's ViewModel. ``pager`` reads the next page of history for
  ## ``loadMoreCommits``; a pane made without one pages nothing.
  withViewModel proc(dispose: proc()): VCSVM =
    let changedFiles = createSignal(newSeq[VCSFileRow]())
    let selectedHunks = createSignal(newSeq[(int, int)]())

    let fileCount = createMemo[int] proc(): int =
      changedFiles.val.len

    let selectedHunkCount = createMemo[int] proc(): int =
      selectedHunks.val.len

    let vm = VCSVM(
      historyViewport: createSignal(Viewport()),
      deepReviewMode: createSignal(false),
      headerTitle: createSignal(""),
      headerIcon: createSignal("\239\132\166"),
      statsText: createSignal(""),
      reviewCommit: createSignal(""),
      traceContexts: createSignal(newSeq[VCSTraceContextRow]()),
      selectedTraceContextId: createSignal(0),
      isGitRepo: createSignal(false),
      errorMessage: createSignal(""),
      currentBranch: createSignal(""),
      branches: createSignal(newSeq[string]()),
      branchDropdownOpen: createSignal(false),
      commits: createSignal(newSeq[VCSCommitRow]()),
      selectedCommitIndices: createSignal(newSeq[int]()),
      lastClickedIndex: createSignal(-1),
      commitFilesMap: createSignal(newSeq[(int, seq[VCSFileRow])]()),
      changedFiles: changedFiles,
      workingTreeFiles: createSignal(newSeq[VCSFileRow]()),
      viewMode: createSignal(vmUnifiedDiff),
      unifiedDiffActive: createSignal(false),
      diffFiles: createSignal(newSeq[VCSDiffFileRow]()),
      documentScroll: createSignal(VCSDocumentScroll()),
      selectedHunks: selectedHunks,
      hunkToolbarVisible: createSignal(false),
      hunkCopyFeedback: createSignal(false),
      lastHunkClickOrdinal: createSignal(-1),
      reviewEntered: createSignal(false),
      historyComplete: createSignal(false),
      pager: pager,
      fileCount: fileCount,
      selectedHunkCount: selectedHunkCount,
      disposeProc: dispose,
    )

    vm.commitPages = createAction(
      proc(ask: VCSCommitPageAsk): PlatformFuture[VCSCommitPage] =
        if not vm.wantsCommitPage(ask):
          # A waiting ask the list has moved past (the page it named came
          # back, or a reload replaced the list) reads nothing and ends
          # here, at once: the run raises, which the action settles as a
          # failure inside this call, and the settle hook drops it like
          # any failure. It does not answer an already-settled future: on
          # JS that future's callback waits for `drainPlatformCallbacks`,
          # which a browser page never calls, so the run would stay in
          # flight and paging would stop.
          raise newException(ValueError,
            "the list has moved past this page")
        vm.pager.read(ask),
      whenBusy = WhenBusy.coalesce,
      onSettled = proc(ask: VCSCommitPageAsk;
                       outcome: Outcome[VCSCommitPage]) =
        # A failed read leaves the list as it was, and the history open, so
        # the next ask reads the page again.
        if outcome.kind == OutcomeKind.answered and vm.wantsCommitPage(ask):
          vm.commits.val = vm.commits.val & outcome.value.rows
          vm.historyComplete.val = outcome.value.complete
          if not vm.pager.taken.isNil:
            vm.pager.taken(ask, outcome.value))
    vm.loadingMore = createMemo[bool] proc(): bool =
      vm.commitPages.inFlight
    vm

# ---------------------------------------------------------------------------
# PLAT-54: a review's Changed Files, in the words every front-end shows
# ---------------------------------------------------------------------------

const VCSNoChangedFilesText* = "No changed files"
  ## What an empty Changed Files section says.

proc vcsStatusLabel*(status: string): string =
  ## A changed file's status letter, from the word a dataset may spell it in.
  case status
  of "added": "A"
  of "deleted": "D"
  of "modified": "M"
  else: status

proc isDiscardableWorkingFile*(status: string): bool =
  ## Whether a working-tree row represents a tracked path whose working-tree
  ## edits can be reverted via `vcs.discardChanges` (`git restore -- <path>`).
  ## Untracked files (`?` / `untracked`) are not tracked in HEAD/index and
  ## cannot be restored by `git restore`.
  status.len > 0 and status != "?" and status != "untracked"

proc discardableWorkingTreePaths*(vm: VCSVM): seq[string] =
  ## Repository-relative paths of all tracked working-tree entries that can be
  ## discarded.
  result = @[]
  if vm.isNil:
    return
  for file in vm.workingTreeFiles.val:
    if isDiscardableWorkingFile(file.status) and file.path.len > 0:
      result.add(file.path)

proc changedFilesHeaderText*(vm: VCSVM): string =
  ## DeepReview-GUI.md §3: "The section header shows the review's file count
  ## and, when the changeset came from local git history, the commit it
  ## belongs to."  A standalone patch names no commit, and then only the file
  ## count is shown. (Moved from the desktop's view, PLAT-54, so the native
  ## VCS panes head a review's files with the same words.)
  if vm.deepReviewMode.val:
    let commit = vm.reviewCommit.val
    if commit.len > 0:
      " (" & $vm.fileCount.val & " files, " & commit & ")"
    else:
      " (" & $vm.fileCount.val & " files)"
  elif vm.selectedCommitIndices.val.len == 1:
    let idx = vm.selectedCommitIndices.val[0]
    if idx >= 0 and idx < vm.commits.val.len:
      " (" & vm.commits.val[idx].hash & ")"
    else: ""
  else:
    ""
