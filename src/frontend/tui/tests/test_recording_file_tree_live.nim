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

import store/types as store_types   # `FilesystemEntryNode`
import ../../host/native_host
import ../../host/project_listing   # the walk's own bounds, read directly

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 47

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

template guarded(name: string; body: untyped) =
  ## A `test` whose body runs under the watchdog.
  test name:
    arm(name)
    body
    disarm()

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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
    checkpoint($tree.rootLabels)
    ck tree.children.len == 0

  guarded "a root at the user's home, or above it, is refused":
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
    let homeTree = recordingFileTree(atHome)
    checkpoint("home: " & $homeTree.rootLabels)
    ck homeTree.children.len == 0
    # `/Users`, `/home`: the folder that holds the home folder.
    let above = root / "trace-above"
    liveRecordingAt(above, root / "users")
    let aboveTree = recordingFileTree(above)
    checkpoint("above home: " & $aboveTree.rootLabels)
    ck aboveTree.children.len == 0
    # Control: a project INSIDE the home folder is still listed.
    let inside = root / "trace-inside"
    liveRecordingAt(inside, home / "project")
    let insideTree = recordingFileTree(inside)
    var files: seq[string] = @[]
    filesUnder(insideTree, files)
    ck files == @[home / "project" / "main.rb"]

  guarded "a shallow system folder is refused (one level below the disk's root)":
    let root = scratch("shallow")
    defer: removeDir(root)
    let trace = root / "trace"
    liveRecordingAt(trace, "/usr")
    ck dirExists("/usr")   # non-vacuity: the folder is there to be walked
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    let tree = recordingFileTree(trace)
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
    try: tree = recordingFileTree(trace)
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
    try: badTree = recordingFileTree(bad)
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
    let tree = recordingFileTree(trace)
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

suite "#892: assertion count":
  test "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
