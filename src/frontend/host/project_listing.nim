## LAYER RULE — `src/frontend/host/` is the NATIVE HOST layer both native
## front-ends share.
## See `host/native_host.nim`'s header for the rule and what it buys.
##
## host/project_listing.nim — the native front-ends' ONE walk of a source
## folder on the live disk, bounded and sorted (the reasons are
## `host/edit_host.nim`'s header, "WHY A LISTING IS BOUNDED AND SORTED").
##
## Two callers, one rule: Edit mode lists the opened folder with it
## (`edit_host`, which re-exports this module), and a replay lists a
## recording's source folders with it when the recording carries no copy of
## them (`native_host.recordingFileTree`, GitHub #892). It lives in its own
## module because `edit_host` imports `native_host`, so `native_host` cannot
## import `edit_host`.
##
## ## TWO SETS OF BOUNDS
##
## Edit mode walks the folder the USER opened, as it always has
## (`EditModeBounds`, the default): every folder is entered, symlinked
## folders too, and the file cap only stops the files being kept.
##
## A replay walks folders named by the RECORDING's metadata, which is
## untrusted input: a root can be a symlink loop, the disk's root or a
## folder of a hundred thousand entries (review of the #892 fix: one link to
## `.` listed a file 34 times, two did not answer in 60 s, and `/usr` was
## walked through 39,788 entries after the cap). `native_host` walks those
## with `LiveListingBounds`: no symlinked folder is entered (a link can only
## lead out of the root or back into it), the walk STOPS at the file cap,
## and a budget of entries and of time ends it whatever the tree's shape.
## Each stop sets `truncated`, so the tree can say it is partial.

import std/[algorithm, monotimes, os, strutils, times]

const
  MaxProjectFiles* = 2000
    ## The listing's ceiling. Large enough that no ordinary project reaches it,
    ## small enough that a stray checkout of a monorepo does not stall the
    ## first frame.

  SkippedDirectories* = [
    ".git", ".hg", ".svn", ".jj",
    "node_modules", "target", "build", "dist", "__pycache__",
    ".direnv", ".venv", "nimcache", ".nimcache"]
    ## Directories whose contents are not a user's source.
    ##
    ## A DENY LIST AND NOT AN ALLOW LIST, deliberately: an allow list of
    ## extensions would hide the file a user came to edit the moment their
    ## project uses a suffix nobody thought of, and "my file is not in the
    ## tree" is a worse failure than "the tree has a build directory in it".

type
  ListingBounds* = object
    ## How far a walk may go. The default value is Edit mode's walk.
    skipLinkedDirs*: bool
      ## Do not enter a symlinked folder.
    stopAtCap*: bool
      ## Stop the whole walk at `MaxProjectFiles`, rather than enter the
      ## remaining folders to count what they hold.
    maxEntries*: int
      ## Stop after seeing this many entries (files and folders); 0: no bound.
    deadline*: MonoTime
      ## Stop once this time has passed; the zero value: no bound.

const
  EditModeBounds* = ListingBounds()
    ## Edit mode's walk, unchanged by #892: the user opened this folder.

  MaxLiveListingEntries* = 20_000
    ## The live walk's entry budget: ten times the file cap, so an ordinary
    ## source tree with its skipped build folders never reaches it.
  LiveListingBudget* = initDuration(milliseconds = 1500)
    ## The live walk's time budget. The walk runs while a recording opens,
    ## before its first frame.

proc liveListingBounds*(deadline: MonoTime): ListingBounds =
  ## The bounds of a walk of a folder a recording names (see the header).
  ListingBounds(skipLinkedDirs: true, stopAtCap: true,
                maxEntries: MaxLiveListingEntries, deadline: deadline)

template LiveListingBounds*: ListingBounds =
  ## `liveListingBounds` with a fresh time budget.
  liveListingBounds(getMonoTime() + LiveListingBudget)

type
  ProjectListing* = object
    ## What `listProjectFiles` found.
    files*: seq[string]
      ## Project-relative paths, sorted, at most `MaxProjectFiles` of them.
    truncated*: bool
      ## Whether the walk hit the cap. Reported so the file tree can say so;
      ## see the module header.
    scanned*: int
      ## How many files the walk saw before the cap, INCLUDING the ones it
      ## kept. A non-vacuity floor for a test: a listing of zero over a
      ## directory that has files is a defect, and `scanned` is what tells the
      ## two apart.
    dirsEntered*: int
      ## How many folders the walk read, the root included.

proc listProjectFiles*(root: string;
                       bounds = EditModeBounds): ProjectListing =
  ## Every source file under `root`, project-relative and sorted, within
  ## `bounds` (Edit mode's walk by default).
  result = ProjectListing(files: @[], truncated: false, scanned: 0)
  if not dirExists(root):
    return
  let timed = bounds.deadline != default(MonoTime)
  var seen = 0
  var stack = @[root]
  while stack.len > 0:
    if timed and getMonoTime() > bounds.deadline:
      result.truncated = true
      break
    if bounds.stopAtCap and result.files.len >= MaxProjectFiles:
      result.truncated = true
      break
    let dir = stack.pop()
    inc result.dirsEntered
    var entries: seq[(PathComponent, string)] = @[]
    var overBudget = false
    try:
      for kind, entry in walkDir(dir):
        inc seen
        if bounds.maxEntries > 0 and seen > bounds.maxEntries:
          overBudget = true
          break
        entries.add (kind, entry)
    except OSError:
      # An unreadable directory is skipped rather than fatal: a project with
      # one root-owned subdirectory in it is still a project, and refusing the
      # whole listing would make the editor unopenable for a reason the user
      # did not ask about.
      continue
    if overBudget:
      result.truncated = true
    for (kind, entry) in entries:
      let name = extractFilename(entry)
      case kind
      of pcDir, pcLinkToDir:
        if kind == pcLinkToDir and bounds.skipLinkedDirs:
          continue
        if name.startsWith(".") and name notin [".config", ".github"]:
          continue
        if name in SkippedDirectories:
          continue
        stack.add entry
      of pcFile, pcLinkToFile:
        inc result.scanned
        if result.files.len >= MaxProjectFiles:
          result.truncated = true
          continue
        var rel = entry
        if rel.startsWith(root):
          rel = rel[root.len .. ^1]
          while rel.len > 0 and (rel[0] == '/' or rel[0] == '\\'):
            rel = rel[1 .. ^1]
        result.files.add rel
    if overBudget:
      break
  result.files.sort()
