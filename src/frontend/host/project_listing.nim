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

import std/[algorithm, os, strutils]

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

proc listProjectFiles*(root: string): ProjectListing =
  ## Every source file under `root`, project-relative and sorted.
  result = ProjectListing(files: @[], truncated: false, scanned: 0)
  if not dirExists(root):
    return
  var stack = @[root]
  while stack.len > 0:
    let dir = stack.pop()
    var entries: seq[(PathComponent, string)] = @[]
    try:
      for kind, entry in walkDir(dir):
        entries.add (kind, entry)
    except OSError:
      # An unreadable directory is skipped rather than fatal: a project with
      # one root-owned subdirectory in it is still a project, and refusing the
      # whole listing would make the editor unopenable for a reason the user
      # did not ask about.
      continue
    for (kind, entry) in entries:
      let name = extractFilename(entry)
      case kind
      of pcDir, pcLinkToDir:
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
  result.files.sort()
