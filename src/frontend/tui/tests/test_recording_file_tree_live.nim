## test_recording_file_tree_live.nim — the replay FILES pane of the terminal
## and GPUI front-ends on a recording that carries NO copy of its sources.
##
## GitHub #892 (Pxor-Bugs M110; #891/M109 is the editor half of the same
## report): on a Ruby Maze Solver recording, GPUI's Files pane said "no source
## files have been loaded for this recording". `native_host.recordingFileTree`
## is the one producer both native front-ends hand their file tree
## (`loadRecordingPanes`), and it listed ONLY the trace folder's `files/`
## payload: a recording whose payload is missing or empty got an empty tree.
##
## The rule is `Filesystem-Pane.md` §Roots, the one the desktop implements
## (`trace_source_paths.importedTraceTreeRoots`, rule 5): *"only when the
## payload holds nothing at all: the live folders. These are the `paths.json`
## folders resolved against the working directory, the recorded source
## folders, or the program and working directory."* The live folders are read
## with the live limits: the directories a source tree is mostly made of by
## weight (`.git`, `node_modules`, build output) are skipped.
##
## THE WALK IS BOUNDED (review of the first fix, 284d23a82): the folders come
## from the recording's metadata, which is untrusted, and the walk runs while
## the recording opens. A root at `/`, at the home folder or above it, one
## level below `/`, or relative to the current folder is refused; no
## symlinked folder is entered; the walk stops at the file cap and within an
## entry and a time budget; and a walk that stopped says so on its root's
## row. Every case runs under a watchdog, so an unbounded walk FAILS BY NAME
## instead of hanging the run.
##
## THE SECOND REVIEW (of 1042a3747): the walk is handed the PRODUCTION
## budgets and one deadline for every root (seen through
## `native_host.liveWalkProbe`); it walks the resolved folder that was
## checked, not a link that can be re-pointed; the roots and the recorded
## folders they come from are capped, and an untrusted list of 100,000
## folders is answered in bounded time; the roots' own checks stop at the
## deadline; a `C:/x` root is refused; and macOS's second spellings
## (`/private/tmp`, `/System/Volumes/Data/...`) are refused like the folders
## they are.
##
## WHY THE TRACE FOLDER IS BUILT HERE rather than recorded: the subject is a
## pure function of the folder's bytes and of the disk, and the case needs a
## recording WITHOUT a payload next to source folders that DO exist, which
## `ct record` never leaves behind on purpose. The folder is a real recording
## shape `native_host` reads through the same metadata reader `ct` imports
## with (`trace_folder_meta.readTraceFolderMeta`): the materialized
## `runtime_tracing` layout — `trace.bin`, `trace_metadata.json` (program,
## workdir) and `trace_paths.json` (the recorded source paths). The source
## folders are real directories in a temporary directory. No mocks.

import std/[algorithm, atomics, json, monotimes, os, strutils, times,
            typedthreads, unittest]
import ../../../common/assertion_tally

import store/types as store_types   # `FilesystemEntryNode`
import ../../host/native_host
import ../../host/project_listing   # the walk's own bounds, read directly

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's static assertion count when no `CHECKS:` line is printed
# (this file prints one, which the lane prefers). The macOS-only cases
# (`when defined(macosx)`) add their 19 there. The suite "a recording not made
# here lists no folder it names" makes 6 of the 161, each once.
const ExpectedAssertions = 161 + (when defined(macosx): 19 else: 0)

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# THE WATCHDOG. The live walk's defect (review of 284d23a82) is a walk with no
# bound in time: a symlink loop or a root at `/` never answers. A case that
# hangs must FAIL BY NAME, not leave the run stuck behind it, so every case
# below arms this thread first: past its deadline it prints the case's name
# and exits 1. (`timeout 900` around the run is the outer backstop.)
# ---------------------------------------------------------------------------

var watchDeadlineMs: Atomic[int64]   # 0: disarmed
var watchName: array[256, char]      # written before the deadline is set
var watchThread: Thread[void]

proc nowMs(): int64 = getMonoTime().ticks div 1_000_000

proc watchdog() {.thread.} =
  while true:
    sleep(100)
    let d = watchDeadlineMs.load(moAcquire)
    if d > 0 and nowMs() > d:
      var name = ""
      for c in watchName:
        if c == '\0': break
        name.add c
      stderr.writeLine "  [FAILED] " & name &
        " — WATCHDOG: no answer before its deadline (an unbounded walk)"
      stderr.flushFile()
      quit(1)

proc arm(name: string; seconds = 60) =
  for i in 0 ..< watchName.len: watchName[i] = '\0'
  for i, c in name:
    if i >= watchName.high: break
    watchName[i] = c
  watchDeadlineMs.store(nowMs() + seconds.int64 * 1000, moRelease)

proc disarm() = watchDeadlineMs.store(0, moRelease)

createThread(watchThread, watchdog)

template withWatchdog(name: string; body: untyped) =
  ## `body` under the watchdog, disarmed however it ends. A body that raises
  ## (unittest reports the exception and goes on) must not leave the timer
  ## armed: it would then fail a later, unguarded case under THIS name.
  arm(name)
  try:
    body
  finally:
    disarm()

template guarded(name: string; body: untyped) =
  ## A `test` whose body runs under the watchdog.
  test name:
    withWatchdog(name):
      body

proc scratch(tag: string): string =
  result = getTempDir() / ("ct_recording_file_tree_live_" & tag & "_" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc writeSource(path: string) =
  createDir(path.parentDir)
  writeFile(path, "# " & path.extractFilename & "\n")

proc multiRootProject(root: string) =
  ## `test-programs/multi_root`'s shape: a runner in `app/` importing modules
  ## from the sibling `shared/`, one of them a package — plus two folders the
  ## live limits must skip.
  for rel in ["app/main.py", "shared/helpers.py", "shared/pkg/__init__.py",
              "shared/pkg/extra.py", "shared/node_modules/dep/index.js",
              "shared/.git/HEAD"]:
    writeSource(root / rel)

proc payloadlessRecording(trace: string; program, workdir: string;
                          paths: openArray[string]) =
  ## A recording folder with NO `files/` payload and no `paths.json`.
  createDir(trace)
  writeFile(trace / "trace.bin", "")
  writeFile(trace / "trace_metadata.json",
            $(%*{"program": program, "workdir": workdir, "args": []}))
  var recorded = newJArray()
  for p in paths: recorded.add %p
  writeFile(trace / "trace_paths.json", $recorded)

proc filesUnder(n: FilesystemEntryNode; acc: var seq[string]) =
  if not n.isFolder:
    acc.add n.path
  for c in n.children:
    filesUnder(c, acc)

proc labelsOf(n: FilesystemEntryNode; acc: var seq[string]; depth = 0) =
  acc.add repeat("  ", depth) & n.text
  for c in n.children:
    labelsOf(c, acc, depth + 1)

proc hitsOf(files: seq[string]; tail: string): int =
  for f in files:
    if f.endsWith(tail): inc result

proc liveTree(trace: string; liveBudget = LiveListingBudget;
              payloadBudget = PayloadListingBudget;
              payloadMaxEntries = MaxPayloadListingEntries): FilesystemEntryNode =
  ## The tree of a recording the record command made here: the folders it
  ## names may be listed (`readsNamedFolders`).
  recordingFileTree(trace, liveBudget = liveBudget, payloadBudget = payloadBudget,
    payloadMaxEntries = payloadMaxEntries, readsNamedFolders = true)

suite "a recording not made here lists no folder it names":

  test "no payload, and the named folders exist: the tree stays empty":
    let root = scratch("notown")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    let tree = recordingFileTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint(files.join("\n"))
    ck tree.children.len == 0
    ck files.len == 0
    # The control: the same recording, own, lists both folders.
    ck liveTree(trace).children.len == 2

  test "no payload: Find in Files searches no folder it names, and says why":
    let root = scratch("notownsearch")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    let refused = recordingSearchScope(trace)
    checkpoint($refused.roots)
    ck refused.roots.len == 0
    ck refused.reason == NotOwnSearchReason
    # The control: the same recording, own, is not refused for that reason
    # (its absolute paths then find no folder by the search's own rule).
    ck recordingSearchScope(trace, readsNamedFolders = true).reason != NotOwnSearchReason

suite "#892: a recording with no payload lists its source folders from the disk":

  test "absolute recorded paths: both folders listed from the disk, every file once":
    let root = scratch("abs")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py",
       project / "shared/pkg/__init__.py", project / "shared/pkg/extra.py"])
    ck not dirExists(trace / "files")
    ck not fileExists(trace / "paths.json")
    let tree = liveTree(trace)
    var labels: seq[string] = @[]
    labelsOf(tree, labels)
    checkpoint(labels.join("\n"))
    # The reporter's symptom: an empty "source folders" container.
    ck tree.children.len == 2
    var roots: seq[string] = @[]
    for c in tree.children: roots.add c.path
    ck roots == @[project / "app", project / "shared"]
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint(files.join("\n"))
    for tail in ["/app/main.py", "/shared/helpers.py",
                 "/shared/pkg/__init__.py", "/shared/pkg/extra.py"]:
      checkpoint(tail & ": " & $files.hitsOf(tail))
      ck files.hitsOf(tail) == 1
    # Every listed path is the file on this disk the recording named.
    var onDisk = 0
    for f in files:
      if fileExists(f): inc onDisk
    ck onDisk == files.len
    # The live limits: a dependency folder and VCS metadata are not sources.
    ck files.hitsOf("/index.js") == 0
    ck files.hitsOf("/HEAD") == 0

  test "workdir-relative recorded paths: resolved against the workdir":
    let root = scratch("rel")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, "app/main.py", project,
      ["app/main.py", "shared/helpers.py", "shared/pkg/extra.py"])
    let tree = liveTree(trace)
    var roots: seq[string] = @[]
    for c in tree.children: roots.add c.path
    checkpoint($roots)
    ck roots == @[project / "app", project / "shared"]
    var files: seq[string] = @[]
    filesUnder(tree, files)
    ck files.hitsOf("/shared/pkg/extra.py") == 1

  test "no recorded paths at all: the program on the disk":
    let root = scratch("program")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
                         [])
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files)
    ck files == @[project / "app" / "main.py"]

  test "folders this machine does not have: still an empty tree, no guess":
    let root = scratch("absent")
    defer: removeDir(root)
    let trace = root / "trace"
    let gone = root / "not-on-this-machine"
    payloadlessRecording(trace, gone / "main.rb", gone,
                         [gone / "main.rb", gone / "lib/maze.rb"])
    let tree = liveTree(trace)
    ck tree.children.len == 0

  test "control: a payload that holds the sources is listed, not the disk":
    let root = scratch("payload")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    writeSource(trace / "files" / "app" / "main.py")
    writeSource(trace / "files" / "shared" / "helpers.py")
    let tree = liveTree(trace)
    var roots: seq[string] = @[]
    for c in tree.children: roots.add c.path
    checkpoint($roots)
    ck roots == @["/app", "/shared"]
    var files: seq[string] = @[]
    filesUnder(tree, files)
    files.sort()
    ck files == @["/app/main.py", "/shared/helpers.py"]
    ck files.hitsOf("extra.py") == 0

proc liveRecordingAt(trace, workdir: string) =
  ## A payload-less recording that names NO source paths and no program on
  ## the disk: rule 5 falls back to its working directory.
  payloadlessRecording(trace, "", workdir, [])

proc rootLabels(tree: FilesystemEntryNode): seq[string] =
  for c in tree.children: result.add c.text

suite "#892 review: the live walk is bounded (untrusted recording metadata)":

  guarded "a symlink loop under a live root: every file once, and the walk ends":
    let root = scratch("loop")
    defer: removeDir(root)
    let project = root / "proj"
    writeSource(project / "app" / "main.py")
    # Two links back to their own folder: the reviewer's measurement was 34
    # copies of a file for one, and no answer in 60 s for two.
    createSymlink(".", project / "app" / "again")
    createSymlink(".", project / "app" / "more")
    # And one out of the root, to the disk's root.
    createSymlink("/", project / "app" / "out")
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
                         [project / "app" / "main.py"])
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files.len & " file(s): " & files[0 ..< min(5, files.len)].join(", "))
    ck tree.children.len == 1
    ck files.hitsOf("/main.py") == 1
    ck files == @[project / "app" / "main.py"]

  guarded "a root at the disk's root is refused, not walked":
    let root = scratch("slash")
    defer: removeDir(root)
    let trace = root / "trace"
    liveRecordingAt(trace, "/")
    let tree = liveTree(trace)
    checkpoint($tree.rootLabels)
    ck tree.children.len == 0

  guarded "a root at the user's home, or above it, is refused":
    # ct-home-sweep: not codetracer state -- HOME is redirected because the
    # rule under test refuses a recording root at the user's home folder.
    let root = scratch("home")
    defer: removeDir(root)
    let savedHome = getEnv("HOME")
    defer: putEnv("HOME", savedHome)
    let home = root / "users" / "someone"
    writeSource(home / "notes.txt")
    writeSource(home / "project" / "main.rb")
    putEnv("HOME", home)
    let atHome = root / "trace-home"
    liveRecordingAt(atHome, home)
    let homeTree = liveTree(atHome)
    checkpoint("home: " & $homeTree.rootLabels)
    ck homeTree.children.len == 0
    # `/Users`, `/home`: the folder that holds the home folder.
    let above = root / "trace-above"
    liveRecordingAt(above, root / "users")
    let aboveTree = liveTree(above)
    checkpoint("above home: " & $aboveTree.rootLabels)
    ck aboveTree.children.len == 0
    # Control: a project INSIDE the home folder is still listed.
    let inside = root / "trace-inside"
    liveRecordingAt(inside, home / "project")
    let insideTree = liveTree(inside)
    var files: seq[string] = @[]
    filesUnder(insideTree, files)
    ck files == @[home / "project" / "main.rb"]

  guarded "a shallow system folder is refused (one level below the disk's root)":
    let root = scratch("shallow")
    defer: removeDir(root)
    let trace = root / "trace"
    liveRecordingAt(trace, "/usr")
    ck dirExists("/usr")   # non-vacuity: the folder is there to be walked
    let tree = liveTree(trace)
    checkpoint($tree.rootLabels)
    ck tree.children.len == 0

  guarded "a relative root is refused, not resolved against the current folder":
    let root = scratch("relative")
    defer: removeDir(root)
    let savedCwd = getCurrentDir()
    defer: setCurrentDir(savedCwd)
    writeSource(root / "elsewhere" / "secret.txt")
    createDir(root / "cwd")
    setCurrentDir(root / "cwd")
    ck dirExists("../elsewhere")   # non-vacuity: it resolves from here
    let trace = root / "trace"
    liveRecordingAt(trace, "../elsewhere")
    let tree = liveTree(trace)
    checkpoint($tree.rootLabels)
    ck tree.children.len == 0

  guarded "the file cap in a tree of many folders: the walk stops there, and the tree says so":
    let root = scratch("cap")
    defer: removeDir(root)
    let project = root / "proj"
    const folders = 300
    const perFolder = 7          # 2100 files: past the 2000-file cap
    for f in 0 ..< folders:
      let dir = project / ("d" & align($f, 3, '0'))
      createDir(dir)
      for i in 0 ..< perFolder:
        writeFile(dir / ("f" & $i & ".txt"), "")
    let trace = root / "trace"
    liveRecordingAt(trace, project)
    let tree = liveTree(trace)
    ck tree.children.len == 1
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files.len & " files; root row: " & $tree.rootLabels)
    ck files.len == MaxProjectFiles
    # The cap is REPORTED (edit_host.nim's header): the live root's own row
    # says the listing stopped at the limit.
    ck tree.children.len == 1 and "limit" in tree.children[0].text
    ck tree.children.len == 1 and tree.children[0].path == project
    # The walk stops at the cap: folders past it are not entered.
    when compiles(listProjectFiles(project, LiveListingBounds).dirsEntered):
      let listing = listProjectFiles(project, LiveListingBounds)
      checkpoint("entered " & $listing.dirsEntered & " of " & $(folders + 1))
      ck listing.truncated and listing.dirsEntered < folders + 1
    else:
      checkpoint("no bounded walk: listProjectFiles enters every folder after the cap")
      ck false

  guarded "the walk's entry budget and time budget stop it, and say so":
    let root = scratch("budget")
    defer: removeDir(root)
    let project = root / "proj"
    for f in 0 ..< 200:
      createDir(project / ("empty" & $f))
    writeSource(project / "main.py")
    when compiles(ListingBounds(maxEntries: 50).maxEntries):
      let byEntries = listProjectFiles(project, ListingBounds(maxEntries: 50))
      checkpoint("entries: entered " & $byEntries.dirsEntered)
      ck byEntries.truncated and byEntries.dirsEntered <= 51
      let byTime = listProjectFiles(project,
        ListingBounds(deadline: getMonoTime() - initDuration(seconds = 1)))
      checkpoint("time: entered " & $byTime.dirsEntered)
      ck byTime.truncated and byTime.dirsEntered <= 1
      # Control: Edit mode's walk (the default) is unchanged — every folder.
      let edit = listProjectFiles(project)
      ck (not edit.truncated) and edit.dirsEntered == 201 and
        edit.files == @["main.py"]
    else:
      checkpoint("no bounded walk: listProjectFiles has no entry or time budget")
      ck false
      ck false
      ck false

suite "#892 review: the payload-less recording's other shapes":

  guarded "a files/ folder that exists but holds nothing: listed from the disk":
    let root = scratch("emptyfiles")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    createDir(trace / "files")
    createDir(trace / "files" / "app")   # a folder, but no file
    ck dirExists(trace / "files")
    let tree = liveTree(trace)
    var roots: seq[string] = @[]
    for c in tree.children: roots.add c.path
    checkpoint($roots)
    ck roots == @[project / "app", project / "shared"]
    var files: seq[string] = @[]
    filesUnder(tree, files)
    ck files.hitsOf("/app/main.py") == 1 and files.hitsOf("/shared/helpers.py") == 1

  guarded "a folder with no recording metadata: an empty tree, no exception":
    let root = scratch("nometa")
    defer: removeDir(root)
    let trace = root / "trace"
    createDir(trace)                     # no trace.bin, no container, no sidecars
    var tree: FilesystemEntryNode
    var raised = ""
    try: tree = liveTree(trace)
    except CatchableError as e: raised = e.msg
    ck raised == ""
    ck tree.children.len == 0
    # A malformed trace_metadata.json makes the metadata reader raise.
    let bad = root / "bad"
    createDir(bad)
    writeFile(bad / "trace.bin", "")
    writeFile(bad / "trace_metadata.json", "{ not json")
    var badTree: FilesystemEntryNode
    raised = ""
    try: badTree = liveTree(bad)
    except CatchableError as e: raised = e.msg
    ck raised == ""
    ck badTree.children.len == 0

  guarded "folder names with spaces and non-ASCII letters are listed as they are":
    let root = scratch("unicode")
    defer: removeDir(root)
    let project = root / "my project" / "café ü"
    writeSource(project / "app dir" / "main.rb")
    writeSource(project / "Лабиринт" / "maze solver.rb")
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app dir" / "main.rb", project,
      [project / "app dir" / "main.rb", project / "Лабиринт" / "maze solver.rb"])
    let tree = liveTree(trace)
    var roots: seq[string] = @[]
    for c in tree.children: roots.add c.path
    checkpoint($roots)
    ck roots == @[project / "app dir", project / "Лабиринт"]
    var files: seq[string] = @[]
    filesUnder(tree, files)
    files.sort()
    ck files == @[project / "app dir" / "main.rb",
                  project / "Лабиринт" / "maze solver.rb"]
    ck tree.children.len == 2 and tree.children[1].text == "Лабиринт"

# ---------------------------------------------------------------------------
# THE SECOND REVIEW of 1042a3747 ("LAND WITH FIXES"). Each case below was
# written before its fix and run red against 1042a3747; see Pxor-Bugs M110's
# Verification entry for the excerpts.
# ---------------------------------------------------------------------------

var probed: seq[tuple[root: string; bounds: ListingBounds; at: MonoTime]]

proc recordProbe(root: string; bounds: ListingBounds) {.nimcall, gcsafe.} =
  ## `native_host.liveWalkProbe`'s test end: what the live walk was handed.
  {.cast(gcsafe).}:
    probed.add (root, bounds, getMonoTime())

var repointLink, repointTo: string

proc repointingProbe(root: string; bounds: ListingBounds) {.nimcall, gcsafe.} =
  ## The race the walk must not lose, made deterministic: right after the
  ## root was checked and right before it is walked, the recording's link
  ## is re-pointed at another folder.
  {.cast(gcsafe).}:
    probed.add (root, bounds, getMonoTime())
    removeFile(repointLink)
    createSymlink(repointTo, repointLink)

proc distinctFolderPaths(base: string; count: int; absolute: bool): seq[string] =
  ## `count` recorded source paths, each in a folder of its own: the
  ## untrusted-metadata shape whose root derivation was O(n²).
  for i in 0 ..< count:
    let rel = "d" & $i & "/x.rb"
    result.add(if absolute: base / rel else: rel)

suite "#892 second review: the bounds are the production bounds, and they hold":

  guarded "the live walk is handed the production budgets, and every root one deadline":
    let root = scratch("probe")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    when compiles(liveWalkProbe):
      probed.setLen(0)
      liveWalkProbe = recordProbe
      defer: liveWalkProbe = nil
      let tree = liveTree(trace)
      let finished = getMonoTime()
      checkpoint($probed.len & " walk(s): " & $tree.rootLabels)
      # Two roots, two walks: the probe sees every one.
      ck probed.len == 2 and tree.children.len == 2
      var deadlines: seq[MonoTime] = @[]
      for p in probed:
        checkpoint(p.root & ": maxEntries " & $p.bounds.maxEntries &
                   ", deadline - now " & $(p.bounds.deadline - p.at))
        # The budgets are ON: a zeroed `MaxLiveListingEntries` means "no
        # bound", a `default(MonoTime)` deadline means "no deadline".
        ck p.bounds.skipLinkedDirs and p.bounds.stopAtCap
        ck p.bounds.maxEntries > 0 and p.bounds.maxEntries == MaxLiveListingEntries
        ck p.bounds.deadline != default(MonoTime)
        # Still in the future when the walk starts (a zero budget is in the
        # past), and no later than one budget after the open.
        ck p.bounds.deadline > p.at
        ck p.bounds.deadline <= finished + LiveListingBudget
        deadlines.add p.bounds.deadline
      # ONE deadline for every root: the budget bounds the open, not each root.
      ck deadlines.len == 2 and deadlines[0] == deadlines[1]
    else:
      checkpoint("no liveWalkProbe: the bounds the walk is handed cannot be seen")
      ck false

  guarded "a symlinked root is walked at the folder it resolves to, the one that was checked":
    let root = scratch("toctou")
    defer: removeDir(root)
    let project = root / "proj"
    writeSource(project / "main.rb")
    let link = root / "link"
    createSymlink(project, link)
    let trace = root / "trace"
    liveRecordingAt(trace, link)
    when compiles(liveWalkProbe):
      probed.setLen(0)
      liveWalkProbe = recordProbe
      defer: liveWalkProbe = nil
      let tree = liveTree(trace)
      checkpoint($probed.len & " walk(s) at " & (if probed.len > 0: probed[0].root else: "-"))
      ck probed.len == 1
      # The walk's root is the resolved folder `liveRootRefusal` accepted,
      # not the link, which could be re-pointed between the check and the
      # walk.
      ck probed.len == 1 and probed[0].root == expandFilename(project)
      # The rows keep the recording's own spelling of the folder.
      ck tree.children.len == 1 and tree.children[0].path == link
      var files: seq[string] = @[]
      filesUnder(tree, files)
      ck files == @[link / "main.rb"]
      # The race itself: the link is re-pointed between the check and the
      # walk (at a folder that would have been refused). The walk still
      # lists the checked folder, not the decoy.
      let decoy = root / "decoy"
      writeSource(decoy / "secret.txt")
      repointLink = link
      repointTo = decoy
      liveWalkProbe = repointingProbe
      let raced = liveTree(trace)
      var racedFiles: seq[string] = @[]
      filesUnder(raced, racedFiles)
      checkpoint("after the re-point: " & $racedFiles)
      ck expandFilename(link) == expandFilename(decoy)   # non-vacuity
      ck racedFiles == @[link / "main.rb"]
    else:
      checkpoint("no liveWalkProbe: the folder walked cannot be seen")
      ck false

  guarded "a symlinked root pointing at the disk's root or at the home folder is refused":
    let root = scratch("linkroot")
    defer: removeDir(root)
    let savedHome = getEnv("HOME")
    defer: putEnv("HOME", savedHome)
    let home = root / "users" / "someone"
    writeSource(home / "project" / "main.rb")
    putEnv("HOME", home)
    createSymlink("/", root / "to-slash")
    createSymlink(home, root / "to-home")
    createSymlink(root / "users", root / "to-above-home")
    for link in ["to-slash", "to-home", "to-above-home"]:
      let trace = root / ("trace-" & link)
      liveRecordingAt(trace, root / link)
      ck dirExists(root / link)   # non-vacuity: the link resolves here
      let tree = liveTree(trace)
      checkpoint(link & ": " & $tree.rootLabels)
      ck tree.children.len == 0

  guarded "the number of live roots is capped, and the cut is said":
    let root = scratch("manyroots")
    defer: removeDir(root)
    let project = root / "proj"
    const roots = 40
    var paths: seq[string] = @[]
    for i in 0 ..< roots:
      let p = project / ("p" & align($i, 2, '0')) / "main.rb"
      writeSource(p)
      paths.add p
    let trace = root / "trace"
    payloadlessRecording(trace, paths[0], project / "p00", paths)
    let tree = liveTree(trace)
    checkpoint($tree.children.len & " root row(s); last: " &
               (if tree.children.len > 0: tree.children[^1].text else: "-"))
    ck tree.children.len < roots
    when compiles(MaxLiveRoots):
      ck tree.children.len == MaxLiveRoots
    else:
      ck false
    ck tree.children.len > 0 and tree.children[^1].text.endsWith(LiveListingLimitNote)

  guarded "untrusted absolute recorded paths in 100,000 folders: the roots are found in bounded time":
    let root = scratch("manyabs")
    defer: removeDir(root)
    let trace = root / "trace"
    let absent = root / "absent"
    payloadlessRecording(trace, absent / "d0" / "x.rb", absent,
                         distinctFolderPaths(absent, 100_000, absolute = true))
    let started = getMonoTime()
    let tree = liveTree(trace)
    checkpoint("answered in " & $(getMonoTime() - started))
    ck tree.children.len == 0   # none of them exists here

  guarded "untrusted relative recorded paths in 100,000 folders: the roots are found in bounded time":
    let root = scratch("manyrel")
    defer: removeDir(root)
    let trace = root / "trace"
    let absent = root / "absent"
    payloadlessRecording(trace, "d0/x.rb", absent,
                         distinctFolderPaths(absent, 100_000, absolute = false))
    let started = getMonoTime()
    let tree = liveTree(trace)
    checkpoint("answered in " & $(getMonoTime() - started))
    ck tree.children.len == 0

  guarded "an untrusted paths.json of 100,000 folders with no payload: bounded too":
    let root = scratch("manypathsjson")
    defer: removeDir(root)
    let trace = root / "trace"
    let absent = root / "absent"
    payloadlessRecording(trace, "d0/x.rb", absent, [])
    var recorded = newJArray()
    for p in distinctFolderPaths(absent, 100_000, absolute = false): recorded.add %p
    writeFile(trace / "paths.json", $recorded)
    let started = getMonoTime()
    let tree = liveTree(trace)
    checkpoint("answered in " & $(getMonoTime() - started))
    ck tree.children.len == 0

  guarded "a deadline already spent: no root is resolved or walked, and the tree says it stopped":
    let root = scratch("spent")
    defer: removeDir(root)
    let project = root / "proj"
    multiRootProject(project)
    let trace = root / "trace"
    payloadlessRecording(trace, project / "app" / "main.py", project / "app",
      [project / "app/main.py", project / "shared/helpers.py"])
    when compiles(liveTree(trace, liveBudget = DurationZero)) and
         compiles(liveWalkProbe):
      probed.setLen(0)
      liveWalkProbe = recordProbe
      defer: liveWalkProbe = nil
      let tree = liveTree(trace,
        liveBudget = initDuration(milliseconds = -1))
      checkpoint($probed.len & " walk(s); rows " & $tree.rootLabels &
                 "; container '" & tree.text & "'")
      # The deadline bounds the roots' `realpath`s and `stat`s too: past it,
      # no root is even checked, so none is walked or listed.
      ck probed.len == 0 and tree.children.len == 0
      # And the empty tree is not presented as "nothing here".
      ck tree.text.endsWith(LiveListingLimitNote)
      # Control: the same recording with the product's budget.
      ck liveTree(trace).children.len == 2
    else:
      checkpoint("no liveBudget: the roots' checks cannot be shown to stop")
      ck false

  guarded "an untrusted paths.json of 250,000 folders beside an empty files/ store: bounded":
    let root = scratch("manystore")
    defer: removeDir(root)
    let trace = root / "trace"
    let absent = root / "absent"
    payloadlessRecording(trace, "d0/x.rb", absent, [])
    createDir(trace / "files")   # a store, so the payload's own roots are looked up
    var recorded = newJArray()
    for p in distinctFolderPaths(absent, 250_000, absolute = false): recorded.add %p
    writeFile(trace / "paths.json", $recorded)
    let started = getMonoTime()
    let tree = liveTree(trace)
    checkpoint("answered in " & $(getMonoTime() - started))
    ck tree.children.len == 0

suite "#892 second review: what a live root may be":

  guarded "a Windows-style C:/x root is refused on this POSIX-only path":
    let root = scratch("drive")
    defer: removeDir(root)
    let savedCwd = getCurrentDir()
    defer: setCurrentDir(savedCwd)
    createDir(root / "cwd")
    writeSource(root / "cwd" / "C:" / "x" / "main.rb")
    setCurrentDir(root / "cwd")
    ck dirExists("C:/x")   # non-vacuity: it resolves against the current folder
    checkpoint("refusal: '" & liveRootRefusal("C:/x") & "'")
    ck liveRootRefusal("C:/x").len > 0
    ck liveRootRefusal("C:\\x").len > 0
    let trace = root / "trace"
    liveRecordingAt(trace, "C:/x")
    let tree = liveTree(trace)
    checkpoint($tree.rootLabels)
    ck tree.children.len == 0

  guarded "/etc, /tmp and /var are refused (one level below the disk's root)":
    for p in ["/etc", "/tmp", "/var"]:
      ck dirExists(p)   # non-vacuity: refused for its depth, not its absence
      let why = liveRootRefusal(p)
      checkpoint(p & ": '" & why & "'")
      ck why.len > 0
    # Control: a folder two levels below a temporary folder is accepted.
    let root = scratch("tmpdepth")
    defer: removeDir(root)
    createDir(root / "proj")
    ck liveRootRefusal(root / "proj") == ""

  guarded "the macOS aliases of a path compare as the path (pure, every platform)":
    when compiles(liveComparablePath("/", darwin = true)):
      # On macOS `/etc`, `/tmp` and `/var` are links into `/private`, and the
      # Data volume is firmlinked at `/System/Volumes/Data`.
      ck liveComparablePath("/private/etc", darwin = true) == "/etc"
      ck liveComparablePath("/private/tmp", darwin = true) == "/tmp"
      ck liveComparablePath("/private/var/folders/x", darwin = true) == "/var/folders/x"
      ck liveComparablePath("/System/Volumes/Data", darwin = true) == "/"
      ck liveComparablePath("/System/Volumes/Data/Users/me", darwin = true) == "/Users/me"
      ck liveComparablePath("/System/Volumes/Data/private/tmp", darwin = true) == "/tmp"
      # Only those: a lookalike is left as it is.
      ck liveComparablePath("/private/other", darwin = true) == "/private/other"
      ck liveComparablePath("/private/tmpx", darwin = true) == "/private/tmpx"
      ck liveComparablePath("/System/Volumes/DataX", darwin = true) == "/System/Volumes/DataX"
      # Elsewhere the paths are what they say.
      ck liveComparablePath("/private/tmp", darwin = false) == "/private/tmp"
      ck liveComparablePath("/System/Volumes/Data/x", darwin = false) == "/System/Volumes/Data/x"
    else:
      checkpoint("no liveComparablePath: aliases are compared as spelled")
      ck false

  when defined(macosx):
    guarded "macOS: /private/etc, /private/tmp and /private/var are refused like /etc, /tmp and /var":
      for p in ["/private/etc", "/private/tmp", "/private/var",
                "/System/Volumes/Data", "/System/Volumes/Data/private",
                "/System/Volumes/Data/private/tmp"]:
        ck dirExists(p)
        let why = liveRootRefusal(p)
        checkpoint(p & ": '" & why & "'")
        ck why.len > 0

    guarded "macOS: a firmlinked home folder is the home folder":
      let root = scratch("firmhome")
      defer: removeDir(root)
      let savedHome = getEnv("HOME")
      defer: putEnv("HOME", savedHome)
      let home = expandFilename(root) / "users" / "someone"
      writeSource(home / "project" / "main.rb")
      putEnv("HOME", home)
      # The same folders through the Data volume's firmlink: no symlink is
      # involved, so resolving symlinks does not unify the spellings.
      let firm = "/System/Volumes/Data" & home
      ck dirExists(firm)
      ck expandFilename(firm) == firm   # realpath leaves the firmlink spelling
      for (p, refused) in [(firm, true), (firm.parentDir, true),
                           (firm / "project", false)]:
        let why = liveRootRefusal(p)
        checkpoint(p & ": '" & why & "'")
        ck (why.len > 0) == refused
      # And the other way round: HOME spelled through the firmlink.
      putEnv("HOME", firm)
      ck liveRootRefusal(home).len > 0
      ck liveRootRefusal(home / "project") == ""

suite "#892 second review: the watchdog":

  test "a guarded body that raises leaves the watchdog disarmed":
    var raised = false
    try:
      withWatchdog("a body that raises"):
        raise newException(ValueError, "the body raised")
    except ValueError:
      raised = true
    ck raised
    # Armed, a later unguarded case would be failed under THIS case's name.
    ck watchDeadlineMs.load(moAcquire) == 0

# ---------------------------------------------------------------------------
# THE PAYLOAD WALK (codetracer-pm issue 2026-12-02, "The native Files tree
# follows symlinked folders in a recording's `files/` store, so a symlink loop
# hangs the open"; found by the review of 21109b31a, Pxor-Bugs M110's notes).
# The #892 work bounded the LIVE walk above; the walk of the recording's OWN
# `files/` store (`native_host.listedEntry`) entered every symlinked folder
# with no visited set, cap or deadline. That store is data the recording
# brought with it (an imported or shared trace folder), so it is not trusted
# to be loop-free. The store is built here, in a temporary folder, the way a
# trace folder holds it: `paths.json` plus `files/<root>/...`.
# ---------------------------------------------------------------------------

proc payloadRecording(trace: string; sources: openArray[string]) =
  ## A trace folder whose `files/` store holds `sources` (store-relative), and
  ## whose `paths.json` names them.
  createDir(trace)
  var recorded = newJArray()
  for s in sources:
    writeSource(trace / "files" / s)
    recorded.add %s
  writeFile(trace / "paths.json", $recorded)

proc folderLabels(n: FilesystemEntryNode; acc: var seq[string]) =
  for c in n.children:
    if c.isFolder:
      acc.add c.text
      folderLabels(c, acc)

var clockReads = 0
var clockOnTimeReads = 0

proc lateClock(): MonoTime {.nimcall, gcsafe.} =
  ## `native_host.payloadClock`'s test end: the real clock for the first
  ## `clockOnTimeReads` reads, an hour later from then on.
  {.cast(gcsafe).}:
    inc clockReads
    result = getMonoTime()
    if clockReads > clockOnTimeReads:
      result = result + initDuration(hours = 1)

proc lateAfter(reads: int) =
  clockReads = 0
  clockOnTimeReads = reads
  payloadClock = lateClock

suite "2026-12-02: the payload walk of a recording's files/ store is bounded":

  guarded "a symlink loop in the files/ store: the open answers, every file once":
    let root = scratch("payloadloop")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["app/main.py", "app/lib/util.py"])
    # Two links from `files/app/` to its parent (`files/` itself) and one
    # from `files/app/lib/` to itself. ONE link to the parent would end at
    # the OS's symlink-resolution limit (32 levels on macOS, 40 on Linux);
    # two make every level twice as wide, so the unbounded walk does not
    # answer. The watchdog fails the case by name when it does not.
    createSymlink("..", trace / "files" / "app" / "up")
    createSymlink("..", trace / "files" / "app" / "again")
    createSymlink(".", trace / "files" / "app" / "lib" / "self")
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    var labels: seq[string] = @[]
    labelsOf(tree, labels)
    checkpoint($files.len & " file(s): " & files[0 ..< min(5, files.len)].join(", "))
    checkpoint(labels[0 ..< min(12, labels.len)].join("\n"))
    ck tree.children.len == 1
    ck tree.children[0].path == "/app"
    # Nothing stopped: an ordinary payload is listed whole, with no note.
    ck tree.children[0].text == "app"
    files.sort()
    ck files == @["/app/lib/util.py", "/app/main.py"]
    # The symlinked folders are not entered, and not listed as folders.
    var folders: seq[string] = @[]
    folderLabels(tree, folders)
    ck folders == @["app", "lib"]

  guarded "a symlinked folder leading out of the store is not entered; a symlinked file is listed":
    let root = scratch("payloadout")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["app/main.py"])
    let elsewhere = root / "elsewhere"
    writeSource(elsewhere / "secret.py")
    createSymlink(elsewhere, trace / "files" / "app" / "ext")
    createSymlink("/", trace / "files" / "app" / "disk")
    # A symlinked FILE is one row, as before: it cannot loop.
    createSymlink(elsewhere / "secret.py", trace / "files" / "app" / "linked.py")
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files.len & " file(s): " & files[0 ..< min(5, files.len)].join(", "))
    files.sort()
    ck files == @["/app/linked.py", "/app/main.py"]
    ck tree.children.len == 1
    ck tree.children[0].text == "app"

  guarded "the payload walk stops at its entry cap, and the root's row says so":
    let root = scratch("payloadcap")
    defer: removeDir(root)
    let trace = root / "trace"
    # `app/main.py` makes `app` the root; the ten files below it are where
    # the cap is reached.
    var sources = @["app/main.py"]
    for i in 0 ..< 10:
      sources.add "app/deep/f" & $i & ".py"
    payloadRecording(trace, sources)
    let tree = liveTree(trace, payloadMaxEntries = 4)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files)
    ck tree.children.len == 1
    # The stop happened in `app/deep`, below the root: the ROOT's row says so.
    ck tree.children[0].text == "app" & LiveListingLimitNote
    ck files.len > 0
    ck files.len < 11
    # Control: the same store under the production cap is listed whole.
    let whole = liveTree(trace)
    var all: seq[string] = @[]
    filesUnder(whole, all)
    ck all.len == 11
    ck whole.children[0].text == "app"

  guarded "a spent payload budget stops the walk, and the root's row says so":
    let root = scratch("payloaddeadline")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["app/main.py", "shared/helpers.py"])
    let tree = liveTree(trace, payloadBudget = initDuration(milliseconds = -1))
    var labels: seq[string] = @[]
    labelsOf(tree, labels)
    checkpoint(labels.join("\n"))
    # One deadline for every root: the first root's walk stops and says so,
    # and the roots after it are not walked (that row is the last one).
    ck tree.children.len == 1
    ck tree.children[0].text == "app" & LiveListingLimitNote
    var files: seq[string] = @[]
    filesUnder(tree, files)
    ck files.len == 0
    # The live phase does not run in its place: the store holds files.
    ck tree.children[0].path == "/app"

  # --- The review of the first payload fix ---------------------------------

  guarded "a store root that is itself a symlink is not followed, nor listed":
    let root = scratch("payloadrootlink")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["lib/util.py"])
    let outside = root / "outside"
    writeSource(outside / "secret.py")
    # `files/app` is a link to a folder outside the store; `paths.json`
    # names `app/main.py`, so `app` is a root.
    createSymlink(outside, trace / "files" / "app")
    writeFile(trace / "paths.json", $(%*["app/main.py", "lib/util.py"]))
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($tree.rootLabels & " " & $files)
    ck tree.rootLabels == @["lib"]
    ck files == @["/lib/util.py"]
    ck files.hitsOf("secret.py") == 0

  guarded "a nested store root below a symlinked folder is not followed, nor listed":
    let root = scratch("payloadnestedlink")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["lib/util.py"])
    let outside = root / "outside"
    writeSource(outside / "b" / "secret.py")
    # The root is `a/b`; `a` is the link, `b` a real folder behind it.
    createSymlink(outside, trace / "files" / "a")
    writeFile(trace / "paths.json", $(%*["a/b/main.py", "lib/util.py"]))
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($tree.rootLabels & " " & $files)
    ck tree.rootLabels == @["lib"]
    ck files == @["/lib/util.py"]
    ck files.hitsOf("secret.py") == 0

  guarded "a store root that climbs out of the store with '..' is not listed":
    let root = scratch("payloaddotdot")
    defer: removeDir(root)
    let trace = root / "trace"
    payloadRecording(trace, ["lib/util.py"])
    # `files/../outside` is the trace folder's own `outside/`, not the store.
    writeSource(trace / "outside" / "secret.py")
    writeFile(trace / "paths.json", $(%*["../outside/secret.py", "lib/util.py"]))
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($tree.rootLabels & " " & $files)
    ck tree.rootLabels == @["lib"]
    ck files.hitsOf("secret.py") == 0

  guarded "a files/ store that is itself a symlink is not followed, nor listed":
    let root = scratch("payloadstorelink")
    defer: removeDir(root)
    let trace = root / "trace"
    createDir(trace)
    let outside = root / "outside"
    writeSource(outside / "app" / "secret.py")
    writeSource(outside / "lib" / "secret2.py")
    # `<trace>/files` is a link to a folder outside the trace folder, with a
    # `paths.json` naming its files (rules 0-3) ...
    createSymlink(outside, trace / "files")
    writeFile(trace / "paths.json", $(%*["app/secret.py", "lib/secret2.py"]))
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($tree.rootLabels & " " & $files)
    ck tree.children.len == 0
    ck files.len == 0
    # ... and without one (rule 4: the store's own scan).
    removeFile(trace / "paths.json")
    let scanned = liveTree(trace)
    var scannedFiles: seq[string] = @[]
    filesUnder(scanned, scannedFiles)
    checkpoint($scanned.rootLabels & " " & $scannedFiles)
    ck scanned.children.len == 0
    ck scannedFiles.len == 0

  guarded "a deadline that passes inside one big folder stops the walk there":
    let root = scratch("payloadbigfolder")
    defer: removeDir(root)
    let trace = root / "trace"
    var sources: seq[string] = @[]
    for i in 0 ..< 600:
      sources.add "app/f" & $i & ".py"
    payloadRecording(trace, sources)
    # The clock the walk reads: on time for the deadline's computation and
    # the folder's own check, past it from then on — so only a check made
    # INSIDE the folder's loop can see it.
    lateAfter(2)
    defer: payloadClock = nil
    let tree = liveTree(trace)
    var files: seq[string] = @[]
    filesUnder(tree, files)
    checkpoint($files.len & " of 600 file(s); clock read " & $clockReads & " time(s)")
    ck tree.children.len == 1
    ck tree.children[0].text == "app" & LiveListingLimitNote
    ck files.len < 600

  guarded "without a paths.json the store's own scan shares the cap, and the root's row says so":
    let root = scratch("payloadscancap")
    defer: removeDir(root)
    let trace = root / "trace"
    for i in 0 ..< 20:
      writeSource(trace / "files" / "app" / ("f" & $i & ".py"))
      writeSource(trace / "files" / "lib" / ("g" & $i & ".py"))
    ck not fileExists(trace / "paths.json")
    let tree = liveTree(trace, payloadMaxEntries = 10)
    var labels: seq[string] = @[]
    labelsOf(tree, labels)
    checkpoint(labels.join("\n"))
    var files: seq[string] = @[]
    filesUnder(tree, files)
    # The scan that finds the roots spent the cap: the root it found says the
    # listing stopped, and nothing more is walked.
    ck tree.children.len == 1
    ck tree.children[0].text.endsWith(LiveListingLimitNote)
    ck files.len == 0
    # Control: under the production cap every file is listed once.
    var all: seq[string] = @[]
    filesUnder(liveTree(trace), all)
    ck all.len == 40

  guarded "a store scan that stops before it finds a file says so on the tree":
    let root = scratch("payloadscanempty")
    defer: removeDir(root)
    let trace = root / "trace"
    # Fifty empty folders and no file: nothing tells whether the payload
    # holds anything until every folder is read.
    for i in 0 ..< 50:
      createDir(trace / "files" / ("d" & $i))
    let tree = liveTree(trace, payloadMaxEntries = 10)
    checkpoint(tree.text & " " & $tree.rootLabels)
    ck tree.children.len == 0
    ck tree.text == "source folders" & LiveListingLimitNote

  guarded "the payload's cap and deadline are shared by its roots":
    let root = scratch("payloadshared")
    defer: removeDir(root)
    let trace = root / "trace"
    var sources: seq[string] = @[]
    for i in 0 ..< 300:
      sources.add "app/f" & $i & ".py"
    for i in 0 ..< 30:
      sources.add "lib/g" & $i & ".py"
    payloadRecording(trace, sources)
    # The cap: `app` (first) reads 300 of its 310 entries and is whole;
    # `lib` reaches the cap after 10 and says so. A cap counted per root
    # would list `lib` whole too.
    let capped = liveTree(trace, payloadMaxEntries = 310)
    checkpoint("cap: " & $capped.rootLabels)
    ck capped.rootLabels == @["app", "lib" & LiveListingLimitNote]
    # The deadline: on time for its own computation, `app`'s entry and the
    # check inside `app` at its 256th entry; past it when `lib` is entered.
    # A deadline taken per root would start `lib` afresh and list it whole.
    lateAfter(3)
    defer: payloadClock = nil
    let timed = liveTree(trace)
    checkpoint("deadline: " & $timed.rootLabels & ", clock read " &
               $clockReads & " time(s)")
    ck timed.rootLabels == @["app", "lib" & LiveListingLimitNote]

  test "the payload walk's production bounds":
    # A zero cap or a zero budget would be "stop at once" for every
    # recording; these are the bounds `recordingFileTree` uses by default.
    ck MaxPayloadListingEntries >= 10 * MaxLiveListingEntries
    ck PayloadListingBudget >= LiveListingBudget

# ---------------------------------------------------------------------------
# #892 from a second cause: a `paths.json` whose relative roots the store does
# not hold. `sourceFolderRootsOf` skips the recording host's absolute paths,
# but a relative entry the store lacks survives that filter (a bare
# `trace.bin` is a root of its own), so the store's own listing was never
# used, and the live phase did not run either: the store holds files. The
# tree stayed empty over a store that holds every source.
# ---------------------------------------------------------------------------

suite "#892: a paths.json whose roots the store does not hold":

  guarded "a paths.json root the store does not hold: the store's sources are listed":
    let root = scratch("unheldroot")
    defer: removeDir(root)
    let trace = root / "trace"
    # The store holds every source, under its relative path ...
    writeSource(trace / "files" / "app" / "main.py")
    writeSource(trace / "files" / "shared" / "helpers.py")
    writeFile(trace / "trace.bin", "")
    # ... and `paths.json` names them by the recording host's absolute paths,
    # plus one relative entry the store does not hold.
    let gone = root / "not-on-this-machine"
    writeFile(trace / "paths.json",
              $(%*[gone / "app/main.py", gone / "shared/helpers.py", "trace.bin"]))
    ck not fileExists(trace / "files" / "trace.bin")
    for own in [false, true]:
      let tree = recordingFileTree(trace, readsNamedFolders = own)
      var files: seq[string] = @[]
      filesUnder(tree, files)
      files.sort()
      checkpoint("unheld paths.json root (readsNamedFolders=" & $own & "): " &
                 $tree.children.len & " row(s), files " & $files)
      ck tree.rootLabels == @["app", "shared"]
      ck files == @["/app/main.py", "/shared/helpers.py"]
    # Control: a root the store DOES hold keeps `paths.json` authoritative;
    # the store's other folder is not listed.
    writeFile(trace / "paths.json", $(%*["app/main.py", "trace.bin"]))
    let held = recordingFileTree(trace)
    checkpoint("held paths.json root: " & $held.rootLabels)
    ck held.rootLabels == @["app"]

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
