## VCS (Version Control System) panel component.
##
## A lazygit-style integrated version control panel shown as a Golden Layout
## component. Displays: branch picker, commit history, and changed files for
## the selected commit.
##
## In DeepReview mode (``data.deepReviewActive``), the panel switches to
## showing the review's changed files from ``data.deepReviewData.files``
## instead of git data.  Clicking a file opens that file's review
## representation in the editor and records the choice in
## ``data.deepReviewSelectedFileIndex``, which the Agent Activity panel's
## per-file coverage table follows (DeepReview-GUI.md §2.1).
##
## Git data is fetched with structured `git` argv calls via Node.js
## `child_process` (available in Electron's renderer process with
## nodeIntegration enabled) — see ``ui/git_cli.nim``.  A reload of the panel
## reads without waiting for git — see ``ui/vcs_reload.nim``.
##
## The panel is never itself a diff.  Clicking a changed file resolves through
## ``VCSVM.openActionFor`` to either a source tab or a unified-diff editor tab
## (``ui/unified_diff.nim``), which is a Monaco document of its own —
## VCS-Panel.md, "Unified Diff View (Editor Integration)".

import
  ui_imports, session_viewmodels

import git_cli
import ../viewmodel/page_lifetime
import agent_activity
from agent_trace_sync import resolveEditorForPath
from unified_diff import requestDocumentScroll
from ../viewmodel/viewmodels/diff_target import isWholeCommitTarget
import ../viewmodel/viewmodels/vcs_vm
import vcs_reload
import ../viewmodel/viewmodels/review_entry
from ../viewmodel/viewmodels/review_session import
  ReviewSession, reviewSessionFrom

from isonim/web/dom_api as isonim_dom_api import nil
import ../viewmodel/input/dom_pointer
from ../viewmodel/input/dom_pane_presses import readerOf
from ../viewmodel/input/pane_presses import pressVcs
from std/jsffi import JsObject
import isonim/web/web_renderer
import ./panel_host
from ../viewmodel/session_vm import SessionViewModel
import ../viewmodel/views/isonim_vcs_view

var vcsVMInstances*: JsAssoc[int, VCSVM] = JsAssoc[int, VCSVM]{}
var vcsComponentRefs: JsAssoc[int, VCSComponent] = JsAssoc[int, VCSComponent]{}

proc syncLegacyVCSIntoVM*(self: VCSComponent)

# ---------------------------------------------------------------------------
# File watching constants (Task #68)
# ---------------------------------------------------------------------------

const
  refreshIntervalMs = VCSRefreshIntervalMs
    ## Periodic auto-refresh interval in milliseconds — the one interval every
    ## front-end's VCS pane refreshes at (`vcs_vm.VCSRefreshIntervalMs`).
  debounceMs = 1000
    ## Minimum interval between successive refreshes.

# ---------------------------------------------------------------------------
# Commit graph lane-tracking algorithm
# ---------------------------------------------------------------------------


const branchPalette = [
  "#818CF8", "#FB923C", "#4ADE80",
  "#F472B6", "#38BDF8", "#A78BFA",
]
  ## Colour palette cycled across branch lanes.
  ## Mirrors ``branchColors`` in ``isonim_vcs_view.nim``.

type GraphLane = object
  waitingFor: string ## full hash this lane is tracking towards
  colorIdx: int      ## index into branchPalette

type GraphRow = object
  ## Per-commit graph data: lane cells, dot position, and merge connectors.
  cells: seq[VCSGraphCell]
  dotLane: int                       ## column of the commit dot (-1 = none)
  connectors: seq[VCSGraphConnector] ## bezier connectors for this row
  dotStartsLane: bool ## no lane led into the dot (branch tip): no line above it
  dotEndsLane: bool   ## the commit has no parent (root): no line below it

proc computeGraphRows(commits: seq[VCSCommit]): seq[GraphRow] =
  ## Assign branch-graph columns to each commit, computing merge/fork connectors.
  ##
  ## Algorithm (newest → oldest):
  ##
  ##  1. Collect ALL lanes waiting for this commit's hash.  The first match is
  ##     the "primary" lane that becomes the dot position.  Any additional
  ##     matches are lanes whose branches **converge** here (fork in forward
  ##     time) — they get a connector drawn back to the dot lane and are then
  ##     cleared.
  ##  2. If no lane claims the commit, open a fresh lane (branch tip).
  ##  3. Build the row cells: gckDot at the primary lane, gckLine at every other
  ##     active lane, gckEmpty otherwise.
  ##  4. Advance the primary lane to the first parent, or clear it for roots.
  ##  5. For each additional merge parent open a new lane and record a connector
  ##     so the view can draw a right-angle curve to it.
  ##  6. **Lane compaction**: remove lanes whose ``waitingFor`` is empty so that
  ##     the graph doesn't grow unboundedly wide.  Each row's cells are built
  ##     using the pre-compaction indices so the visual stays correct.
  result = newSeq[GraphRow](commits.len)
  var lanes: seq[GraphLane] = @[]
  var nextColor = 0

  for i, commit in commits:
    let myHash = $commit.fullHash
    if myHash.len == 0:
      result[i] = GraphRow(dotLane: -1)
      continue

    # Collect all lanes that converge on this commit.
    var myLane = -1
    var convergeLanes: seq[int] = @[]   ## additional lanes that end here
    for j in 0 ..< lanes.len:
      if lanes[j].waitingFor == myHash:
        if myLane < 0:
          myLane = j           ## primary dot lane
        else:
          convergeLanes.add(j) ## branch that merges back here

    # No lane claimed us → new branch tip: its line starts at the dot.
    let startsLane = myLane < 0
    # Reuse the first freed (empty) slot before appending a new column so
    # that lane positions stay stable and the graph doesn't grow unboundedly.
    if myLane < 0:
      for k in 0 ..< lanes.len:
        if lanes[k].waitingFor.len == 0:
          myLane = k
          lanes[myLane] = GraphLane(
            waitingFor: myHash,
            colorIdx: nextColor mod branchPalette.len,
          )
          inc nextColor
          break
      if myLane < 0:
        myLane = lanes.len
        lanes.add(GraphLane(
          waitingFor: myHash,
          colorIdx: nextColor mod branchPalette.len,
        ))
        inc nextColor

    # Build row cells (sized to current lane count).
    # Converging lanes use gckEmpty: the top-half connector (vcs-gc-conn-tl /
    # vcs-gc-conn-tr) provides the top-half vertical line and curve, so the
    # slot only needs to exist for width reservation — no extra line is drawn.
    var row = newSeq[VCSGraphCell](lanes.len)
    for j in 0 ..< lanes.len:
      if j == myLane:
        row[j] = VCSGraphCell(kind: gckDot, colorIdx: lanes[j].colorIdx)
      elif j in convergeLanes:
        row[j] = VCSGraphCell(kind: gckEmpty)  # connector draws the visual
      elif lanes[j].waitingFor.len > 0:
        row[j] = VCSGraphCell(kind: gckLine, colorIdx: lanes[j].colorIdx)
      # else gckEmpty (zero-value default)

    # Connectors: start with converging lanes (branches that forked from here
    # in forward time), then merge-parent lanes (extra parents of this commit).
    var connectors: seq[VCSGraphConnector] = @[]

    # Convergence connectors: curve from side lane back to dot lane.
    # ``isTop = true`` tells the view to draw the top-half of the connector
    # (from row top → row centre), matching the merge-in visual in the designer
    # reference where a feature branch curves back into the main lane.
    for cl in convergeLanes:
      connectors.add(VCSGraphConnector(
        fromLane: cl,
        toLane:   myLane,
        colorIdx: lanes[cl].colorIdx,
        isTop:    true,
      ))
      lanes[cl].waitingFor = ""  # this lane is done after convergence

    # Advance primary lane to first parent (or clear for root commits).
    if commit.parents.len > 0:
      lanes[myLane].waitingFor = $commit.parents[0]
    else:
      lanes[myLane].waitingFor = ""

    # Merge-parent connectors: each extra parent opens a new lane.
    # Reuse a freed slot before appending a new column; if no free slot
    # exists, append.  The slot uses gckEmpty — the branch-out connector
    # draws the bottom-half visual via its border-right / border-left.
    for pIdx in 1 ..< commit.parents.len:
      let extraColor = nextColor mod branchPalette.len
      inc nextColor
      var newLane = -1
      for k in 0 ..< lanes.len:
        if lanes[k].waitingFor.len == 0:
          newLane = k
          lanes[newLane] = GraphLane(
            waitingFor: $commit.parents[pIdx],
            colorIdx: extraColor,
          )
          break
      if newLane < 0:
        newLane = lanes.len
        row.add(VCSGraphCell(kind: gckEmpty))  # slot for width; connector draws the visual
        lanes.add(GraphLane(
          waitingFor: $commit.parents[pIdx],
          colorIdx: extraColor,
        ))
      connectors.add(VCSGraphConnector(
        fromLane: myLane,
        toLane:   newLane,
        colorIdx: extraColor,
      ))

    result[i] = GraphRow(cells: row, dotLane: myLane, connectors: connectors,
                         dotStartsLane: startsLane,
                         dotEndsLane: commit.parents.len == 0)

    # Trailing compaction: trim empty slots from the END of the lane array
    # only.  Interior empty slots are kept in place so that active lanes to
    # their right don't shift left (which would cause visual position jumps
    # across rows).  New branches reuse interior empty slots before appending.
    while lanes.len > 0 and lanes[^1].waitingFor.len == 0:
      lanes.setLen(lanes.len - 1)

proc loadCommits(self: VCSComponent; cwd: cstring; skip = 0) =
  ## Fetch the page of commits starting at ``skip`` synchronously and put it
  ## in the panel — `loadMoreCommits`' read, which answers the user's scroll.
  ## A reload reads the first page without waiting (`ui/vcs_reload`).
  self.applyCommitPage(commitPageNow(cwd, skip), skip)

proc loadChangedFilesForIndex*(self: VCSComponent; cwd: cstring;
                               commitIndex: int) =
  ## Load changed files for the commit at ``commitIndex`` and store the result
  ## in ``commitFilesCache``.  A no-op if the index is out of range.
  ##
  ## Synchronous: it answers the user expanding a commit. A reload reads the
  ## expanded commits' files without waiting (`vcs_reload.readPanelReload`).
  if commitIndex < 0 or commitIndex >= self.commits.len:
    return
  if self.commitFilesCache.isNil:
    self.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
  self.changedFiles = commitFilesNow(cwd, self.commits[commitIndex].hash)
  self.commitFilesCache[commitIndex] = self.changedFiles

proc getWorkingDirectory(self: VCSComponent): cstring =
  gitWorkingDirectory(self.data)

proc owningSession(self: VCSComponent): ReplaySession =
  ## The window tab this panel belongs to, or nil when it is in none yet.
  ##
  ## Every tab builds its own `VCSComponent` (`session.ui.componentMapping`),
  ## but `self.data.startOptions` always reads the ACTIVE tab's — and this
  ## panel's refresh timer keeps running while another tab is shown. A replay
  ## tab's panel must not decide it has no project folder because a New File
  ## tab happens to be in front.
  if self.isNil or self.data.isNil:
    return nil
  self.data.sessionOfComponent(Component(self))

proc hasNoProjectFolder(self: VCSComponent): bool =
  ## Does this panel's OWN session have no project folder (New File)?
  let session = self.owningSession()
  if session.isNil:
    sessionHasNoProjectFolder(self.data)
  else:
    startOptionsHaveNoProjectFolder(session.startOptions)

proc showNoProjectFolder(self: VCSComponent) =
  ## The session has no project folder (Welcome screen → New File): drop
  ## every repository-derived value, so `syncLegacyVCSIntoVM` hands the
  ## ViewModel the "No project folder is open." absence and nothing else.
  ## The ViewModel side of the same state is `VCSVM.setNoProjectFolder`.
  self.isGitRepo = false
  self.errorMessage = cstring(NoProjectFolderText)
  self.currentBranch = cstring""
  self.branches = @[]
  self.commits = @[]
  self.changedFiles = @[]
  self.workingTreeChanges = @[]
  self.selectedCommitIndices = @[]
  self.lastClickedCommitIndex = -1
  self.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
  self.branchDropdownOpen = false

proc startFileWatching(self: VCSComponent)

proc refreshVCSData*(self: VCSComponent) =
  ## Reload all VCS data from git, WITHOUT WAITING FOR IT (VCS-Panel.md, "An
  ## auto-refresh never stalls the window"; codetracer-pm issue
  ## `2026-10-23-vcs-reload-after-a-detected-change-runs-git-synchronously`).
  ##
  ## The reads are issued and this returns; the panel keeps showing what it
  ## showed until all of them have answered, and then takes the new state in
  ## one step (`vcs_reload.applyPanelState`) and redraws. A reload requested
  ## while one is reading follows it: the one in flight is applied, then read
  ## again. An answer read for a working directory or a set of expanded
  ## commits the panel no longer shows is discarded and read again
  ## (`vcs_reload.requestPanelReload`).
  ##
  ## Every reload goes this way: the auto-refresh's after a check found a
  ## change, the first load, the refresh control and the one after a branch
  ## checkout. None of their callers reads the panel's git state between the
  ## call and the next render — each only pushes the panel into its
  ## ViewModel, which the reload does again when it applies.
  # NO PROJECT FOLDER, NO GIT. A New File session's folder is empty, and an
  # empty working directory reaches git as "the platform's default" — the
  # process's own directory — so the panel drew the history of whatever
  # repository CodeTracer was launched from (codetracer-pm issue 2026-10-21).
  # `Welcome-Screen.md` §"New file, and what it creates" settles what this
  # session shows instead: the same absence as Test Results and Constraints.
  # Shown at once: it needs no git.
  if self.hasNoProjectFolder():
    self.watchAfterReload = false
    self.showNoProjectFolder()
    return
  if self.reload.isNil:
    self.reload = VcsPanelReload()
  requestPanelReload(self.reload,
    proc(): VcsReloadTarget =
      let cwd = self.getWorkingDirectory()
      VcsReloadTarget(workingDirectory: (if cwd.isNil: "" else: $cwd),
                      expanded: self.selectedCommitIndices),
    proc(): bool = self.hasNoProjectFolder(),
    proc(reads: VcsReloadReads) =
      let branchBefore = self.currentBranch
      self.applyPanelState(panelStateOf(reads))
      # Another branch than before, checked out here or outside: the agent's
      # panes of this tab show it too. The first load is no change.
      if not branchBefore.isNil and branchBefore.len > 0 and
          self.currentBranch != branchBefore:
        syncBranchesOfTab(self.owningSession())
      if self.watchAfterReload:
        # The first load has landed: watch the repository it found, as the
        # synchronous first load did right after it returned.
        self.watchAfterReload = false
        if self.isGitRepo:
          self.startFileWatching()
      self.syncLegacyVCSIntoVM()
      data.redraw())

proc adoptExternalState*(self: VCSComponent) =
  ## For a caller that writes the panel's state itself instead of reading it
  ## from git (`agentic_session_launcher.syncVcs`): the reload in flight, if
  ## any, is given up (`vcs_reload.releaseInFlight`), and the auto-refresh
  ## the first load would have started does not start, so nothing read from
  ## git replaces the state the caller writes. A panel the caller initialised
  ## before its first load never loads or watches either.
  self.reload.releaseInFlight()
  self.watchAfterReload = false

proc commitRows(self: VCSComponent): seq[VCSCommitRow]

proc loadMoreCommits*(self: VCSComponent) =
  ## Append the next page of commits to ``self.commits`` and push the
  ## updated list to the VM.  Guards against concurrent fetches with
  ## ``self.loadingMore``.
  ##
  ## The caller is an IntersectionObserver on a sentinel at the bottom of the
  ## commit list, which fires again every time the list is rebuilt.  It is
  ## therefore this proc's job — not the observer's — to be a no-op once the
  ## history is exhausted; see ``allCommitsLoaded``.
  if self.loadingMore:
    return
  if self.allCommitsLoaded:
    return
  if not self.isGitRepo:
    return
  self.loadingMore = true
  let vm = if vcsVMInstances.hasKey(data.tabScopedId(self)): vcsVMInstances[data.tabScopedId(self)] else: nil
  if not vm.isNil:
    vm.setLoadingMore(true)
  let cwd = self.getWorkingDirectory()
  self.loadCommits(cwd, skip = self.commitOffset)
  self.loadingMore = false
  if not vm.isNil:
    vm.setLoadingMore(false)
    vm.setCommits(self.commitRows(), self.selectedCommitIndices,
                  self.lastClickedCommitIndex)

proc resetAndRefreshVCS*(self: VCSComponent) =
  ## Force the panel to reload from the current workspace folder.
  if self.isNil:
    return
  self.initialized = false
  self.commitOffset = 0
  # Paired with `commitOffset`: a fresh paging window must be allowed to fetch
  # again, otherwise a repo that grew since the last load can never show its
  # new commits.
  self.allCommitsLoaded = false
  self.refreshVCSData()
  self.syncLegacyVCSIntoVM()

# ---------------------------------------------------------------------------
# File watching — auto-refresh & debounce (Task #68)
# ---------------------------------------------------------------------------

proc scheduleRefresh(self: VCSComponent)

proc openDebounceWindow(self: VCSComponent) =
  ## Start (or restart) the 1-second window during which further refresh
  ## triggers are ignored.
  if self.debounceTimerId != -1:
    # A window still open from an earlier check would otherwise close this
    # one early when its own timer fires.
    windowClearTimeout(self.debounceTimerId)
  self.debounceActive = true
  self.debounceTimerId = windowSetTimeout(
    proc() =
      self.debounceActive = false
      self.debounceTimerId = -1,
    debounceMs)

proc requestSnapshotCheck(self: VCSComponent) =
  ## Compare the repository with the last snapshot WITHOUT waiting for git
  ## (VCS-Panel.md, "An auto-refresh never stalls the window"; codetracer-pm
  ## issue
  ## `2026-10-21-vcs-auto-refresh-runs-git-synchronously-on-the-renderer-main-thread`).
  ##
  ## `git_cli.requestRefreshCheck` issues the status and log reads together
  ## and answers when both have; until then the panel keeps showing what it
  ## showed. A trigger during the check queues exactly one more. The answer
  ## is dropped when the panel's working directory changed while it was
  ## read, or the session became folderless — it describes a repository the
  ## panel no longer shows; the next tick reads the right one.
  ##
  ## The first answer after `startFileWatching` is the baseline: recorded,
  ## not compared, because the panel was just loaded from the same state.
  if self.refreshCheck.isNil:
    self.refreshCheck = VcsRefreshCheck()
  requestRefreshCheck(self.refreshCheck,
    proc(): cstring = self.getWorkingDirectory(),
    proc(): bool = self.hasNoProjectFolder(),
    proc(snapshot: string; current: bool) =
      if self.refreshOnFocus.isNil:
        return  # Closed while the check read.
      if current:
        if self.lastStatusSnapshot.isNil:
          self.lastStatusSnapshot = cstring(snapshot)
        elif cstring(snapshot) != self.lastStatusSnapshot:
          self.lastStatusSnapshot = cstring(snapshot)
          # Does not wait either: the reload applies and redraws when its
          # reads have answered (`refreshVCSData`).
          self.refreshVCSData()
      # THE DEBOUNCE WINDOW OPENS WHEN A CHECK ANSWERS, as it did when the
      # reads were synchronous and "after the read" was the same moment as
      # "after the trigger". Opening it at the trigger instead would make it
      # swallow a focus event that arrives while the check is in flight —
      # the one trigger the spec says must not be dropped. A trigger during
      # the window is still ignored: the check that just answered is at most
      # a second old.
      self.openDebounceWindow())

proc debouncedRefreshGitData(self: VCSComponent) =
  ## Check the repository for changes unless the debounce window is open;
  ## the window opens when the check answers (`requestSnapshotCheck`).
  if self.debounceActive:
    return

  # A session with no project folder has no repository to watch: running the
  # snapshot below would read the launch directory's. If this panel still
  # shows a repository (it watched one before the session became folderless),
  # replace it with the absence once.
  if self.hasNoProjectFolder():
    if self.isGitRepo:
      self.lastStatusSnapshot = cstring""
      self.refreshVCSData()
      data.redraw()
    return

  self.requestSnapshotCheck()

proc scheduleRefresh(self: VCSComponent) =
  ## Schedule the next periodic auto-refresh tick. Cancels any existing
  ## timer first to avoid duplicate timers.
  if self.refreshTimerId != -1:
    windowClearTimeout(self.refreshTimerId)
  self.refreshTimerId = windowSetTimeout(
    proc() =
      self.refreshTimerId = -1
      self.debouncedRefreshGitData()
      self.scheduleRefresh(),
    refreshIntervalMs)

proc stopFileWatching(self: VCSComponent) =
  ## End what `startFileWatching` began, if it did. A check in flight changes
  ## nothing when it answers, and none follows it.
  if self.refreshOnFocus.isNil:
    return
  windowClearTimeout(self.refreshTimerId)
  windowClearTimeout(self.debounceTimerId)
  let listener = self.refreshOnFocus
  {.emit: """
    window.removeEventListener('focus', `listener`);
  """.}
  self.refreshOnFocus = nil
  if not self.refreshCheck.isNil:
    self.refreshCheck.followUp = false

proc startFileWatching(self: VCSComponent) =
  ## Begin periodic auto-refresh and subscribe to window focus events.
  ## Called after the initial git data load, and again after the load of a
  ## panel that was reset (`resetAndRefreshVCS`): what runs already is ended
  ## first, so there is one timer and one listener.
  self.stopFileWatching()

  # Subscribe to focus events so returning to the CodeTracer window
  # triggers an immediate refresh.
  let refreshOnFocus = proc() =
    self.debouncedRefreshGitData()
  self.refreshOnFocus = refreshOnFocus
  {.emit: """
    window.addEventListener('focus', `refreshOnFocus`);
  """.}

  # Initialize timer IDs.
  self.refreshTimerId = -1
  self.debounceTimerId = -1
  self.debounceActive = false

  # The baseline the first tick compares with, read the way every tick
  # reads (`requestSnapshotCheck`), so the two are the same format and an
  # unchanged repository does not reload on the first tick. Nil until it
  # answers: whichever check answers first records the baseline.
  self.lastStatusSnapshot = nil
  self.requestSnapshotCheck()

  # Start the periodic refresh cycle.
  self.scheduleRefresh()

method unregister*(self: VCSComponent) =
  ## A closed panel runs no git: its auto-refresh ends, and a load still in
  ## flight neither starts one nor is followed by another load.
  self.stopFileWatching()
  self.watchAfterReload = false
  self.reload.releaseInFlight()
  procCall Component(self).unregister()

proc ensureVCSVM(self: VCSComponent): VCSVM =
  if self.isNil:
    return nil
  if vcsVMInstances.hasKey(data.tabScopedId(self)):
    return vcsVMInstances[data.tabScopedId(self)]
  result = createPageLived(proc(): VCSVM = createVCSVM())
  vcsVMInstances[data.tabScopedId(self)] = result

proc isDeepReviewMode(self: VCSComponent): bool =
  ## Return true when the VCS panel should show DeepReview changeset data
  ## instead of normal git data.
  self.data.deepReviewActive and not self.data.deepReviewData.isNil

# The hunk editor's selection model and its patch builder used to live here,
# over the raw ``DeepReviewData`` of a DOM-rendered diff panel.  DR-R4 moved
# them into ``VCSVM`` (``viewmodel/viewmodels/vcs_vm.nim``) so that one model
# serves the Monaco diff tab and is testable without a browser; the docked
# panel is not a diff surface and holds no hunk state at all.

proc basename(path: cstring): string =
  let pathStr = $path
  let slashIdx = pathStr.rfind('/')
  if slashIdx >= 0:
    pathStr[slashIdx + 1 .. ^1]
  else:
    pathStr

proc safeStr(s: cstring): string =
  if s.isNil: "" else: $s

proc ensureVCSDataLoaded(self: VCSComponent) =
  if not self.initialized:
    self.initialized = true
    # The load answers later; auto-refresh starts when it is applied, if it
    # found a repository (`refreshVCSData`). Set before the call: a
    # folderless session clears it again, and watches nothing.
    self.watchAfterReload = true
    self.refreshVCSData()

proc reviewDataset(self: VCSComponent): ReviewDataset =
  ## The review this panel is showing, as the ViewModel layer's dataset.
  ##
  ## The projection itself lives in ``viewmodel/viewmodels/review_entry`` —
  ## one generic routine instantiated here over the renderer's
  ## ``DeepReviewData`` and in the headless tests over the native copy of the
  ## same type — so the session title, the changed-file rows, the trace
  ## contexts, the per-file coverage and the traced-function count are derived
  ## by exactly the same code whichever launch path filled
  ## ``data.deepReviewData`` (DeepReview-GUI.md §7).
  reviewDatasetFrom(self.data.deepReviewData)

proc gitChangedRows(self: VCSComponent): seq[VCSFileRow] =
  result = @[]
  for file in self.changedFiles:
    result.add(VCSFileRow(
      status: safeStr(file.status),
      path: safeStr(file.filename),
      baseName: basename(file.filename),
      additions: file.additions,
      deletions: file.deletions,
      coverageText: "",
      selected: false,
    ))

proc commitRows(self: VCSComponent): seq[VCSCommitRow] =
  ## Convert the stored ``VCSCommit`` list to ``VCSCommitRow`` values suitable
  ## for the VM, including the pre-computed graph-lane cells, dot position,
  ## and merge connectors.
  let graphRows = computeGraphRows(self.commits)
  result = @[]
  for i, commit in self.commits:
    let gr = if i < graphRows.len: graphRows[i]
             else: GraphRow(dotLane: -1)
    result.add(VCSCommitRow(
      hash: safeStr(commit.hash),
      message: safeStr(commit.message),
      relativeTime: safeStr(commit.relativeTime),
      date: safeStr(commit.date),
      author: safeStr(commit.author),
      fullHash: safeStr(commit.fullHash),
      graphCells: gr.cells,
      dotLane: gr.dotLane,
      connectors: gr.connectors,
      dotStartsLane: gr.dotStartsLane,
      dotEndsLane: gr.dotEndsLane,
    ))

proc syncLegacyVCSIntoVM*(self: VCSComponent) =
  if self.isNil:
    return
  vcsComponentRefs[data.tabScopedId(self)] = self
  let vm = ensureVCSVM(self)
  if vm.isNil:
    return
  if self.isDeepReviewMode():
    # The view-mode toggle is live in review mode too (VCS-Panel.md, "View
    # mode toggle"), so the VM must carry the component's current position:
    # without this the toggle rendered but changed nothing, because the click
    # resolver reads `VCSVM.viewMode`.
    vm.setViewMode(if self.openFileMode: vmOpenFile else: vmUnifiedDiff)
    # One routine applies the dataset, whichever launch path produced it, and
    # it is the same routine `startReviewNavigation` enters the review with.
    # It also decides the selection: a re-sync keeps the file the reviewer is
    # looking at rather than resetting to the first one.
    let selectedIndex = applyReviewDataset(
      vm, self.reviewDataset(), self.data.deepReviewSelectedTraceContextId)
    # The legacy carriers follow the ViewModel rather than driving it.  Both
    # are review-wide (a review has one selected file and one selected trace
    # context however many VCS panels exist), which is why they live on
    # `Data`.
    if selectedIndex >= 0:
      self.data.deepReviewSelectedFileIndex = selectedIndex
    self.data.deepReviewSelectedTraceContextId = vm.currentTraceContextId()
    return

  self.ensureVCSDataLoaded()
  vm.setDeepReviewMode(false)
  vm.setViewMode(if self.openFileMode: vmOpenFile else: vmUnifiedDiff)
  # `setHeader` clears the review stats and the reviewed commit; the trace
  # contexts are cleared explicitly.  None of the three belongs to a live
  # working tree, and a panel can move out of review mode (VCS-Panel.md,
  # "Data Sources and Instantiation Modes").
  vm.setHeader(safeStr(self.currentBranch))
  vm.setTraceContexts(@[])
  vm.setSelectedTraceContextId(0)
  vm.setGitRepoState(self.isGitRepo, safeStr(self.errorMessage))
  vm.setBranchState(safeStr(self.currentBranch),
                    self.branches.mapIt(safeStr(it)),
                    self.branchDropdownOpen)
  vm.setCommits(self.commitRows(), self.selectedCommitIndices,
                self.lastClickedCommitIndex)
  # Push per-commit file lists from the cache so each expanded accordion shows
  # its own file list independently of the others.
  var fileEntries: seq[(int, seq[VCSFileRow])] = @[]
  for idx in self.selectedCommitIndices:
    if not self.commitFilesCache.isNil and self.commitFilesCache.hasKey(idx):
      var rows: seq[VCSFileRow] = @[]
      for file in self.commitFilesCache[idx]:
        rows.add(VCSFileRow(
          status: safeStr(file.status),
          path: safeStr(file.filename),
          baseName: basename(file.filename),
          additions: file.additions,
          deletions: file.deletions,
          coverageText: "",
          selected: false,
        ))
      fileEntries.add((idx, rows))
  vm.syncCommitFilesMap(fileEntries)
  vm.setChangedFiles(self.gitChangedRows())
  var working: seq[VCSFileRow] = @[]
  for file in self.workingTreeChanges:
    working.add VCSFileRow(status: safeStr(file.status),
                           path: safeStr(file.filename),
                           baseName: basename(file.filename))
  vm.setWorkingTreeFiles(working)
  # The docked panel is never a diff (#561): a unified diff is its own editor
  # tab.  Both are cleared explicitly so a panel that once hosted one — the
  # agentic session launcher used to push its review diff in here — cannot
  # leave a stale diff behind.
  vm.setUnifiedDiff(false, @[])
  vm.setHunkState(@[], false, false)

proc openUnifiedDiffTab*(self: VCSComponent; target: string) =
  ## Open (or focus) a dedicated editor-area tab showing the unified diff for
  ## ``target`` — ``file:<path>``, ``commit:<hash>``, ``commit:<hash>:<path>``
  ## or ``Working Tree``.  The tab is keyed by the target, so clicking the same
  ## file twice focuses the tab that is already showing it (#611).
  ##
  ## The tab is a ``Content.UnifiedDiff`` document — a Monaco editor over the
  ## assembled diff (``ui/unified_diff.nim``) — not a second instance of this
  ## panel.  VCS-Panel.md, "Unified Diff View (Editor Integration)": "Uses the
  ## standard CodeTracer Monaco editor".
  let newId = self.data.generateId(Content.UnifiedDiff)
  self.data.openLayoutTab(Content.UnifiedDiff, newId, isEditor = true,
                          path = cstring("diff:" & target))

proc repositoryRoot(self: VCSComponent): cstring =
  ## Absolute path of the git work tree root.
  ##
  ## Every path git reports (``diff-tree --numstat``, ``status --porcelain``,
  ## …) is relative to this directory, while the editor addresses files by
  ## absolute path.  The working directory is only a fallback: it is not
  ## necessarily the repository root, so joining against it would break for
  ## projects opened at a subdirectory.
  let cwd = self.getWorkingDirectory()
  let top = gitExec(@[cstring"rev-parse", cstring"--show-toplevel"], cwd)
  if top.isNil or top.len == 0: cwd else: top

proc absoluteRepoPath(self: VCSComponent; path: string): cstring =
  if path.len == 0 or utils.isAbsolutePath(path):
    cstring(path)
  else:
    cstring($self.repositoryRoot() & "/" & path)

proc dispatchOpenAction(self: VCSComponent; action: VCSOpenAction) =
  ## Perform the side effect a resolved ``VCSOpenAction`` names.
  ##
  ## Both branches focus an already-open document rather than opening a second
  ## one: ``openLayoutTab`` matches a diff tab by ``independentTabPath`` and
  ## ``openTab`` matches a source tab by its editor tab path.
  case action.kind
  of voaNone:
    discard
  of voaDiffTab:
    self.openUnifiedDiffTab(action.target)
    # A file under an expanded commit opens the commit's whole-commit
    # document; bring the file's section to the top (VCS-Panel.md, "Changed
    # Files").
    if isWholeCommitTarget(action.target) and action.path.len > 0:
      requestDocumentScroll(self.data, action.target, action.path)
  of voaSourceFile:
    # VCS-005: open the file itself.  git hands us a repository-relative path
    # and the editor needs an absolute one, otherwise the tab load is issued
    # for a path that does not exist unless some already-open tab happens to
    # end with it.
    #
    # A REVIEW OPENED FROM A DATASET is the exception, and deliberately so.
    # Its files are addressed by their path in the *reviewed* repository, which
    # is the only name the dataset knows and the only one that means anything
    # on a machine that is not the one the dataset was collected on.  Resolving
    # it here would join it onto `git rev-parse --show-toplevel` of whatever
    # repository the terminal happened to be in — for a dataset from a ticket,
    # an unrelated tree — and produce a path that exists nowhere.  The index
    # serves such a tab from the dataset's own `sourceContent`
    # (`index/config.reviewSourceLookup`), so no absolute path is needed and
    # fabricating one would only mislabel the tab.
    #
    # The test is `isReviewDatasetSession`, not "is a review active".  A review
    # started over a *live trace diff* (DeepReview-GUI.md §1, launch method 2:
    # a trace recorded with `--with-diff`) has the real working tree in front
    # of it and its index process was never handed a dataset, so its tabs are
    # still read from disk and still need the absolute path — the repository is
    # right there, and `ct` may well have been run from a subdirectory of it.
    # Those tabs are matched to their dataset entry by the component-suffix
    # rule in `common/review_source_paths`, which exists for exactly this case.
    if self.data.isReviewDatasetSession():
      self.data.openTab(cstring(action.path), ViewSource)
    else:
      self.data.openTab(self.absoluteRepoPath(action.path), ViewSource)

proc handleVCSFileSelection(self: VCSComponent; index: int;
                            path, target, status: string) =
  ## Dispatcher over ``VCSVM.openActionFor`` — the decision itself lives in
  ## the ViewModel so it is testable without a browser
  ## (``src/tests/gui/tests/vcs/vcs_vm_test.nim``).
  ##
  ## DeepReview-GUI.md §3: "Clicking a file **opens it in the editor** ...
  ## Clicking must not merely change a selection index — clicking is the
  ## navigation gesture, and it works identically in normal VCS mode and in
  ## DeepReview mode."  Review mode used to return here after updating the
  ## selection index, so a reviewer could click every changed file and never
  ## open one.
  let vm = self.ensureVCSVM()
  if vm.isNil:
    return
  if self.isDeepReviewMode():
    # The VM is the selection's home — a re-sync carries it across by path —
    # so the click is recorded there first and the legacy index follows.
    discard selectReviewRow(vm, index)
    self.data.deepReviewSelectedFileIndex = index
    self.syncLegacyVCSIntoVM()
  else:
    vm.setViewMode(if self.openFileMode: vmOpenFile else: vmUnifiedDiff)
  self.dispatchOpenAction(vm.openActionFor(index, path, target, status))

proc handleTraceContextSelection(self: VCSComponent; id: int) =
  ## The reviewer picked a trace context in this panel's header
  ## (DeepReview-GUI.md §6: "The selected trace context can be changed without
  ## leaving the review").
  ##
  ## The selection is review-wide, so it is stored on ``Data`` alongside the
  ## dataset it indexes rather than inside one panel.
  ##
  ## NOTE (M42b): the review's recordings are not loaded — `--deepreview`
  ## forces an empty recording id — so switching context cannot yet change
  ## the *data* any panel shows.  What this milestone delivers is the control
  ## and its state; re-driving the overlay from the newly selected recording
  ## is DR-R6, which is blocked on that gap.
  if not self.isDeepReviewMode():
    return
  let vm = self.ensureVCSVM()
  if not vm.isNil:
    vm.setSelectedTraceContextId(id)
  self.data.deepReviewSelectedTraceContextId = id
  self.syncLegacyVCSIntoVM()

proc focusDockedPanel(data: Data; content: Content) =
  ## Make ``content``'s panel the visible tab of whichever stack hosts it.
  ##
  ## Layout-System.md, "DeepReview and the Layout", obligation 2 — "Focus, not
  ## relocation": "the three review panels stay wherever the user put them,
  ## but the stack hosting each is retargeted at it ... No panel is moved
  ## between stacks and no stack is created for one."  A layout with no such
  ## panel is left alone rather than having one grafted in.
  ##
  ## The startup path performs the same retarget on the layout *config* before
  ## GoldenLayout is built (``deepreview_layout.focusReviewFileList`` /
  ## ``focusReviewActivityPane``); this is the same rule for the launch paths
  ## whose layout is already live.
  if data.isNil or data.ui.layout.isNil:
    return
  for _, component in data.ui.componentMapping[content]:
    if component.isNil or component.layoutItem.isNil or
        component.layoutItem.parent.isNil:
      continue
    component.layoutItem.parent.setActiveContentItem(component.layoutItem)
    return

proc startReviewNavigation*(self: VCSComponent) =
  ## Enter a review on this panel — the host half of the one review-entry
  ## routine (``review_entry.enterReview``).
  ##
  ## DeepReview-GUI.md §7, "Transition into a Review", is performed in full by
  ## a single call: the VCS panel populates with the changeset (step 1), the
  ## Agent Activity panel's DeepReview section populates (step 4 — §2.1: "It
  ## must not require a live agent session"), the three panels are focused,
  ## and the first modified file opens in the editor (step 2).  There is no
  ## path that can reach a review with one of those left undone, because there
  ## is only one path.
  ##
  ## This proc supplies what the ViewModel layer cannot: the review dataset
  ## behind ``data.deepReviewData`` and the GoldenLayout side effects.  All
  ## three launch paths (``ct review``, a trace with an associated diff,
  ## the agentic handoff) arrive here through ``startDeepReviewNavigation``.
  if self.isNil or not self.isDeepReviewMode():
    return
  let vm = self.ensureVCSVM()
  if vm.isNil:
    return
  let dataset = self.reviewDataset()
  # RV-6 — the agent session the dataset named, already resolved by `ct`
  # (`src/ct/review_session.nim`) and forwarded through `StartOptions`.
  #
  # Nil is the ordinary case and projects to the "absent" state, which
  # `enterReview` treats as "this review has no session" and leaves the
  # conversation alone.  A reference that would *not* resolve is not nil: it
  # arrives with an explicit state and the backend's message, so the panel
  # can say why (DeepReview-GUI.md §2.1).
  let session = reviewSessionFrom(self.data.startOptions.reviewSession)
  # Latched before entry so an Agent Activity panel that finishes mounting
  # after this call — the mount retries asynchronously — lands in the same
  # state, and so the legacy conversation sync cannot wipe it.
  rememberReviewSessionForAgentActivity(session)
  discard enterReview(
    vm,
    dataset,
    proc(action: VCSOpenAction) = self.dispatchOpenAction(action),
    proc() =
      focusDockedPanel(self.data, Content.VCS)
      focusDockedPanel(self.data, Content.AgentActivity),
    self.data.deepReviewSelectedTraceContextId,
    conversation = agentActivityConversationVM(),
    session = session)
  # The legacy carriers follow the ViewModel (see `syncLegacyVCSIntoVM`).
  self.data.deepReviewSelectedFileIndex =
    max(vm.reviewRowIndexForPath(selectedReviewPath(vm)), 0)
  self.data.deepReviewSelectedTraceContextId = vm.currentTraceContextId()

proc startDeepReviewNavigation*(data: Data) =
  ## The single host entry point for a review, whichever launch path started
  ## it: find the docked VCS panel of the current layout and enter the review
  ## on it.
  ##
  ## Requires a mounted GoldenLayout — `openLayoutTab` walks `data.ui.layout`
  ## — so callers must not invoke it before `initLayout` has run.  It is
  ## deliberately safe to call repeatedly: `enterReview` refreshes the review's
  ## data every time and performs the *entry* (focus, open the first file)
  ## exactly once per panel, which is Layout-System.md's obligation 3.  DR-R1
  ## enforced that with a module-level `var` here; the flag now lives on the
  ## panel's own ViewModel, where a headless test can observe it and where two
  ## panels cannot share one answer.
  ##
  ## The review-mode check comes first: a call that arrives with no review
  ## data must not count as an entry, or the real review that starts a moment
  ## later would find the one-shot already spent (which is exactly what the
  ## old ordering did).
  if data.isNil or not data.deepReviewActive or data.deepReviewData.isNil:
    return
  if data.ui.layout.isNil:
    return
  for _, component in data.ui.componentMapping[Content.VCS]:
    let vcsComponent = cast[VCSComponent](component)
    if vcsComponent.isNil:
      continue
    vcsComponent.startReviewNavigation()
    return
  cerror "vcs: startDeepReviewNavigation: no docked VCS panel in the layout; " &
    "the review starts with no file open"

proc openReviewDataset*(data: Data; dataset: DeepReviewData) =
  ## AA-3 — enter a review over a dataset that arrived while this window was
  ## already open, because the reviewer selected an evidence tool call in the
  ## Agent Activity session feed (DeepReview-GUI.md §2.1.1).
  ##
  ## It is deliberately *not* a fourth way to open a review.  It publishes the
  ## dataset exactly where the other three launch paths publish theirs and
  ## then calls the one host entry point, so from `startDeepReviewNavigation`
  ## downwards — `enterReview`, the VCS panel, the diff tabs, the flow overlay
  ## — nothing can tell which path it was.  The only thing this adds is the
  ## re-arming, which is what makes a *second* dataset behave like a first.
  ##
  ## The new review **replaces** the one the window is showing rather than
  ## opening beside it, which is what `ct review <PATH>` does: a review has no
  ## workspace and no panel of its own (§2), so two concurrent reviews would
  ## need two VCS panels, two changed-files selections and two answers to
  ## "which review is this editor tab from".
  ##
  ## `startOptions.reviewSession` is deliberately left alone: the reviewer is
  ## still reading the same agent session, and it is that session's own feed
  ## they clicked in.  Only which of its datasets is under review changed.
  if data.isNil or dataset.isNil:
    return
  data.deepReviewData = dataset
  # Kept in step with the renderer's copy for the same reason
  # `startReviewForTraceDiff` does it: `syncLegacyVCSIntoVM` re-reads the
  # review from `data.deepReviewData` on every render, and other surfaces
  # read `startOptions.deepReview`.
  data.startOptions.deepReview = dataset
  data.startOptions.withDeepReview = true
  data.deepReviewActive = true
  data.deepReviewSelectedFileIndex = 0
  # Zero is the contract's "not chosen yet", which the VCS panel resolves to
  # the new dataset's first declared context.  Carrying the previous review's
  # id over would select a context this dataset may not declare.
  data.deepReviewSelectedTraceContextId = 0
  if not data.ui.isNil:
    for _, component in data.ui.componentMapping[Content.VCS]:
      let vcsComponent = cast[VCSComponent](component)
      if vcsComponent.isNil:
        continue
      resetReviewEntry(vcsComponent.ensureVCSVM())
  startDeepReviewNavigation(data)

proc startReviewForTraceDiff*(data: Data; diff: Diff; title: string;
                              traceLabel: string; recordingId: string) =
  ## Launch method 2 of DeepReview-GUI.md §1: the opened trace is associated
  ## with a diff, so the session *is* a review of that diff.
  ##
  ## It publishes the assembled dataset exactly where the other two paths
  ## publish theirs and then calls the one entry routine, so nothing
  ## downstream — the VCS panel, the diff tabs, the Agent Activity section —
  ## can tell which launch path it was.
  ##
  ## A review that is already active is left alone: a trace opened *into* a
  ## running review (`ct review` loads no trace today, but a session can
  ## gain one) must not have its exported dataset replaced by the bare diff.
  if data.isNil or diff.isNil or diff.files.len == 0:
    return
  if data.deepReviewActive and not data.deepReviewData.isNil:
    return
  data.deepReviewData = reviewDataForTraceDiff(
    diff, title, traceLabel, recordingId)
  if data.deepReviewData.files.len == 0:
    data.deepReviewData = nil
    return
  data.deepReviewActive = true
  data.startOptions.deepReview = data.deepReviewData
  startDeepReviewNavigation(data)

proc setRestoredEditorValue(editor: MonacoEditor; text: cstring) {.importjs: """
(function(ed, txt) {
  try {
    var model = ed && ed.getModel ? ed.getModel() : null;
    if (model) {
      if (model.getAllDecorations && model.deltaDecorations) {
        var ids = model.getAllDecorations().map(function(d) { return d.id; });
        if (ids.length > 0) model.deltaDecorations(ids, []);
      }
      model.setValue(txt);
    } else if (ed && ed.setValue) {
      ed.setValue(txt);
    }
  } catch (e) {}
})(#, #)""".}

proc reloadEditorsAfterDiscard(self: VCSComponent; paths: seq[string]) =
  ## After `git restore -- <paths>` completes, sync any open Monaco editor tab
  ## displaying one of those paths so the editor reflects the restored disk text
  ## immediately instead of showing stale pre-discard edits.
  let root = $self.repositoryRoot()
  for rel in paths:
    if rel.len == 0:
      continue
    let full =
      if utils.isAbsolutePath(rel) or root.len == 0: rel
      else: root & "/" & rel
    let ed = resolveEditorForPath(full)
    if not ed.isNil and not ed.monacoEditor.isNil:
      let diskText = fsReadTextFile(cstring(full))
      if not diskText.isNil:
        if not ed.flow.isNil:
          try: ed.flow.clear()
          except: discard
        setRestoredEditorValue(ed.monacoEditor, diskText)

proc discardWorkingFiles(self: VCSComponent; paths: seq[string]) =
  ## Revert tracked working-tree edits via the VCS facade and refresh open
  ## editors + VCS working-tree state immediately.
  if self.isNil or paths.len == 0:
    return
  let cwd = self.getWorkingDirectory()
  discardChangesInWorkingTree(paths, cwd, onDone = proc() =
    self.reloadEditorsAfterDiscard(paths)
    self.lastStatusSnapshot = nil
    self.refreshVCSData()
    self.syncLegacyVCSIntoVM())

proc vcsCallbacks(component: VCSComponent): VCSCallbacks =
  ## What the pane's controls do, on `component`'s git data.
  VCSCallbacks(
    onToggleBranchDropdown: proc() =
      component.branchDropdownOpen = not component.branchDropdownOpen
      component.syncLegacyVCSIntoVM(),
    onCheckoutBranch: proc(branch: string) =
      component.branchDropdownOpen = false
      component.commitOffset = 0
      component.allCommitsLoaded = false
      component.selectedCommitIndices = @[]
      component.lastClickedCommitIndex = -1
      component.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
      discard gitUserExec(@[cstring"checkout", cstring(branch)],
                          component.getWorkingDirectory())
      component.refreshVCSData()
      component.syncLegacyVCSIntoVM(),
    onSelectCommit: proc(index: int) =
      component.selectedCommitIndices = @[index]
      component.lastClickedCommitIndex = index
      component.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
      component.loadChangedFilesForIndex(component.getWorkingDirectory(), index)
      component.syncLegacyVCSIntoVM(),
    onSelectFile: proc(index: int; path, target, status: string) =
      component.handleVCSFileSelection(index, path, target, status),
    onToggleUnifiedDiff: proc() =
      component.openFileMode = not component.openFileMode
      component.syncLegacyVCSIntoVM(),
    onSetTraceContext: proc(id: int) =
      component.handleTraceContextSelection(id),
    onRefresh: proc() =
      component.refreshVCSData()
      component.syncLegacyVCSIntoVM(),
    onOpenFileDiff: proc(target: string) =
      component.openUnifiedDiffTab(target),
    onDiscardFile: proc(path: string) =
      component.discardWorkingFiles(@[path]),
    onDiscardAll: proc() =
      let vm = ensureVCSVM(component)
      if not vm.isNil:
        let paths = vm.discardableWorkingTreePaths()
        if paths.len > 0:
          component.discardWorkingFiles(paths),
    onOpenCommit: proc(index: int; target: string) =
      ## A plain click on a commit: expand it (exclusively, as a plain click
      ## always has) and open its whole-commit diff — VCS-Panel.md, "Commit
      ## History". A click on an expanded commit keeps it expanded.
      if index notin component.selectedCommitIndices:
        component.selectedCommitIndices = @[index]
        component.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
        component.loadChangedFilesForIndex(component.getWorkingDirectory(),
                                           index)
      component.lastClickedCommitIndex = index
      component.syncLegacyVCSIntoVM()
      component.openUnifiedDiffTab(target),
    onToggleCommitExpand: proc(index: int; ctrl: bool; shift: bool) =
      ## Multi-select accordion toggle.
      ## • ctrl+click  — toggle this commit in/out of the expanded set.
      ## • shift+click — expand the range from lastClickedCommitIndex to index.
      ## • plain click — exclusive expand, or collapse if already sole selection.
      let cwd = component.getWorkingDirectory()
      if ctrl:
        # Toggle individual commit without affecting others.
        var newSel = component.selectedCommitIndices
        let pos = newSel.find(index)
        if pos >= 0:
          newSel.delete(pos)
          # Cache entry is left intact; it is simply no longer visible since
          # the index is absent from selectedCommitIndices.
        else:
          newSel.add(index)
          component.loadChangedFilesForIndex(cwd, index)
        component.selectedCommitIndices = newSel
        component.lastClickedCommitIndex = index
      elif shift and component.lastClickedCommitIndex >= 0:
        # Range-select from anchor to current index (inclusive).
        let lo = min(component.lastClickedCommitIndex, index)
        let hi = max(component.lastClickedCommitIndex, index)
        var newSel = component.selectedCommitIndices
        for i in lo..hi:
          if i notin newSel:
            newSel.add(i)
            component.loadChangedFilesForIndex(cwd, i)
        component.selectedCommitIndices = newSel
        # Do not update anchor on shift+click (matches standard list behaviour).
      else:
        # Plain click: exclusive select or collapse when already sole.
        if component.selectedCommitIndices == @[index]:
          component.selectedCommitIndices = @[]
          component.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
        else:
          component.selectedCommitIndices = @[index]
          component.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
          component.loadChangedFilesForIndex(cwd, index)
        component.lastClickedCommitIndex = index
      component.syncLegacyVCSIntoVM(),
    onLoadMoreCommits: proc() =
      component.loadMoreCommits()
      component.syncLegacyVCSIntoVM(),
  )

# The panel host mounts each VCS pane into the container GoldenLayout creates
# (`ui/panel_host`); the factory has created the pane's component by then.
setPanelRenderer(Content.VCS,
  proc(r: WebRenderer; host: isonim_dom_api.Element;
       session: SessionViewModel): isonim_dom_api.Element =
    # The pane of the tab whose container holds `host` — each tab's VCS pane
    # has its own ViewModel (`tabScopedId`).
    let componentId = panelHostComponentId(host)
    let component = VCSComponent(
      data.hostTabComponent(host, Content.VCS, componentId))
    let vm = if component.isNil: nil else: ensureVCSVM(component)
    if vm.isNil:
      return isonim_dom_api.createElement(isonim_dom_api.document, cstring"div")
    component.syncLegacyVCSIntoVM()
    renderVCSPanel[WebRenderer, isonim_dom_api.Element](
      r, vm, component.vcsCallbacks()))

# ---------------------------------------------------------------------------
# A press on a changed file or a commit's expander (K34, K53)
# ---------------------------------------------------------------------------
#
# The pointer rows `vcs.open-file-diff` and `vcs.toggle-commit`, performed on
# the element the key router's hit test found (`input/dom_pointer`), with the
# callbacks of the pane the element is in: its host's VCS component, as the
# panel renderer above finds it.

proc closestVcsHost(element: JsObject): isonim_dom_api.Element {.importjs:
  "((e) => (e && e.closest && e.closest('[id^=\"vCSComponent-\"]')) || null)(#)".}

proc vcsOfPress(p: ElementPress): tuple[component: VCSComponent, vm: VCSVM] =
  let host = closestVcsHost(p.element)
  if cast[JsObject](host).isNil:
    return
  let component = VCSComponent(
    data.hostTabComponent(host, Content.VCS, panelHostComponentId(host)))
  if component.isNil:
    return
  (component, ensureVCSVM(component))

for operation in ["vcs.open-file-diff", "vcs.toggle-commit"]:
  closureScope:
    let op = operation
    registerElementOperation(op, proc(p: ElementPress): bool =
      let (component, vm) = vcsOfPress(p)
      if vm.isNil:
        return false
      result = pressVcs(vm, component.vcsCallbacks(), op, readerOf(p.element))
      if result:
        # Both elements sit inside one with a press of its own — a file's
        # View Diff button in the file's row, a commit's expander in its
        # header — and their press is not also that row's (the file
        # opened, the commit's diff shown). The press is performed on the
        # element as it bubbles (`dom_pointer`), so stopping it here keeps
        # it from the row.
        discard p.event.stopPropagation())
