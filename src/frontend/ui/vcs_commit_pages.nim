## The later pages of the VCS panel's commit history: how a page is read
## without holding the window, how its rows continue the graph, and which
## panel takes it.
##
## `VCSVM.loadMoreCommits` holds the rules (one read at a time, nothing past
## the end of the history, a page only for the list it was asked for) and asks
## the pager this module makes. The panel's first page comes with its reload
## (`vcs_reload`).
##
## Apart from `ui/vcs.nim`, which needs a whole window session to run, so that
## `frontend/tests/vcs_panel_reload_test.nim` can page a real repository.

import std/sequtils

import ui_imports

import git_cli
import vcs_reload
import ../viewmodel/viewmodels/vcs_vm
from nim_everywhere/async_compat import PlatformFuture
from isonim/services/deferred import newDeferred, resolve

proc safeStr(s: cstring): string =
  if s.isNil: "" else: $s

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

proc commitRowsOf*(commits: seq[VCSCommit]): seq[VCSCommitRow] =
  ## Convert a ``VCSCommit`` list to ``VCSCommitRow`` values suitable for the
  ## VM, including the pre-computed graph-lane cells, dot position, and merge
  ## connectors.
  let graphRows = computeGraphRows(commits)
  result = @[]
  for i, commit in commits:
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
      parents: commit.parents.mapIt(safeStr(it)),
    ))

proc commitOfRow(row: VCSCommitRow): VCSCommit =
  ## The panel's own record of a commit a page brought (`commitRowsOf`'s
  ## inverse).
  VCSCommit(hash: cstring(row.hash), message: cstring(row.message),
            relativeTime: cstring(row.relativeTime), date: cstring(row.date),
            fullHash: cstring(row.fullHash), author: cstring(row.author),
            parents: row.parents.mapIt(cstring(it)))

proc commitPagerOf*(panels: JsAssoc[int, VCSComponent]; id: int;
                    maker: VCSComponent;
                    directoryOf: proc(panel: VCSComponent): cstring):
                      VCSCommitPager =
  ## The `VCSVM.loadMoreCommits` service of the panel registered in
  ## ``panels`` under ``id``: the page after ``skip`` read with
  ## ``git log --skip`` (the reload's argv and parser,
  ## `vcs_reload.commitPageArgs` / `commitPageOf`) in the panel's directory,
  ## without holding the window while git runs (`git_cli.gitReadLater`). Its
  ## rows are laid out in continuation of the commits the panel holds when
  ## git answers; the ViewModel appends them only if the list is still the
  ## one the page was asked for, and then the panel's own list follows
  ## (`taken`).
  ##
  ## THE PANEL IS LOOKED UP AT EACH USE, not captured: the ViewModel outlives
  ## the component it was made for (a layout that is reset makes a new
  ## component under the same id, and `ui/vcs.ensureVCSVM` hands it the same
  ## ViewModel). ``maker``, the component the ViewModel is made for, stands
  ## in until a panel is registered.
  ##
  ## A failed read answers "" like every `git_cli` read, which parses as an
  ## empty page and so ends the history — what the synchronous read did.
  proc panel(): VCSComponent =
    if panels.hasKey(id): panels[id] else: maker
  VCSCommitPager(
    read: proc(ask: VCSCommitPageAsk): PlatformFuture[VCSCommitPage] =
      let answer = newDeferred[VCSCommitPage]("vcs commit page")
      gitReadLater(commitPageArgs(ask.skip), directoryOf(panel()),
        proc(output: cstring) =
          let held = panel().commits
          let page = commitPageOf(output)
          let rows = commitRowsOf(held & page)
          answer.resolve(VCSCommitPage(
            rows: rows[held.len .. ^1],
            complete: page.len < CommitPageSize)))
      answer.future,
    taken: proc(ask: VCSCommitPageAsk; page: VCSCommitPage) =
      panel().applyCommitPage(page.rows.mapIt(commitOfRow(it)), ask.skip))
