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
## WHY THE TRACE FOLDER IS BUILT HERE rather than recorded: the subject is a
## pure function of the folder's bytes and of the disk, and the case needs a
## recording WITHOUT a payload next to source folders that DO exist, which
## `ct record` never leaves behind on purpose. The folder is a real recording
## shape `native_host` reads through the same metadata reader `ct` imports
## with (`trace_folder_meta.readTraceFolderMeta`): the materialized
## `runtime_tracing` layout — `trace.bin`, `trace_metadata.json` (program,
## workdir) and `trace_paths.json` (the recorded source paths). The source
## folders are real directories in a temporary directory. No mocks.

import std/[algorithm, json, os, strutils, unittest]

import store/types as store_types   # `FilesystemEntryNode`
import ../../host/native_host

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 18

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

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

suite "#892: assertion count":
  test "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
