## The rules a recording's path list is read by (`recording_paths`), on
## recordings planted in a scratch folder. Every file a planted path list
## points at outside the recording is a stand-in made in the same scratch
## folder, so a broken rule reads or writes only there, and the tests check
## that it did not.
##
## The rules that depend on the ruling about an absolute path used as a name
## are in `recording_path_names_test.nim`; the tests here hold under either.

import std/[json, os, posix, sequtils, strutils, unittest]
import ./recording_paths
import ./trace_container
import ../../common/trace_source_paths

proc scratch(name: string): string =
  result = getTempDir() / ("ct-recording-paths-" & name & "-" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result)

const SecretText = "stand-in for a file outside the recording\n"

proc plantOutside(root: string): string =
  ## A folder beside the recording, with a file the recording must not read.
  result = root / "outside"
  createDir(result)
  writeFile(result / "secret.txt", SecretText)

proc listed(recording: string): seq[string] =
  for node in parseJson(readFile(recording / "paths.json")):
    result.add node.getStr()

proc anyFileHolds(folder, text: string): bool =
  if not dirExists(folder):
    return false
  for path in walkDirRec(folder):
    if readFile(path) == text:
      return true

suite "a path from a recording names a file below its files/ folder":
  test "a .. part is resolved as text on either separator, never above its start":
    for (raw, name) in [("a/../b", "b"), ("a/b/../../c", "c"),
                        ("a\\..\\b", "b"), ("a/..\\b", "b")]:
      check recordingPathName(raw) == name
      check recordingName(raw).inFolder
    for (raw, name) in [("/a/../b", "b"), ("C:\\a\\..\\b", "b"),
                        ("\\\\host\\share\\..\\x", "host/x")]:
      check recordingPathName(raw, absoluteAsName = true) == name
    for raw in ["..", "../x", "x/..", "..\\x", "./../x", "a/../../x",
                "/..", "C:\\..\\x", "\\\\..\\x"]:
      check recordingPathName(raw) == ""
      check recordingPathName(raw, absoluteAsName = true) == ""
      check recordingPathName(raw, absoluteAsName = false) == ""

  test "with resolveDotParts off, a .. part is refused wherever it is":
    for raw in ["..", "../x", "x/..", "a/../b", "a/b/../../c", "a\\..\\b",
                "..\\x", "a/..\\b", "./../x", "/a/../b", "C:\\a\\..\\b",
                "\\\\host\\share\\..\\x"]:
      check recordingName(raw, absoluteAsName = true,
                          resolveDotParts = false).name == ""

  test "an empty path, a NUL byte and an empty name are refused":
    for raw in ["", ".", "./", "/", "\\", "a\0b"]:
      check recordingPathName(raw, absoluteAsName = true) == ""
      check recordingPathName(raw, absoluteAsName = false) == ""

  test "a relative path keeps its parts, with / between them":
    check recordingPathName("src/main.nr") == "src/main.nr"
    check recordingPathName("src\\main.nr") == "src/main.nr"
    check recordingPathName("./src//lib/./a.py") == "src/lib/a.py"
    check recordingName("src/main.nr").inFolder

  test "an own record run's path has its .. parts resolved, never above its root":
    check recordingName("/p/app/../lib/a.py", absoluteAsName = true,
                        resolveDotParts = true).name == "p/lib/a.py"
    check recordingName("src/../x.c", resolveDotParts = true).name == "x.c"
    for raw in ["../x.c", "/../x.c", "a/../../x.c", "C:\\..\\x.c"]:
      check recordingName(raw, absoluteAsName = true,
                          resolveDotParts = true).name == ""
    # With it off, a .. is refused.
    check recordingName("/p/app/../lib/a.py", absoluteAsName = true,
                        resolveDotParts = false).name == ""

  test "a name that is kept has no .. part and no empty part":
    for raw in ["a/b.c", "x\\y\\z.c", "deep/./er/f.c"]:
      let name = recordingPathName(raw)
      check name.len > 0
      check not name.split('/').anyIt(it == ".." or it.len == 0)

suite "a recording's path list, rewritten to names below files/":
  test "nothing outside the recording is read, by any spelling":
    let root = scratch("outside")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let rec = root / "rec"
    createDir(rec / "sub")
    writeFile(rec / "main.py", "print(1)\n")
    writeFile(rec / "paths.json", $(%*[
      outside / "secret.txt",
      "../outside/secret.txt",
      "sub/../../outside/secret.txt",
      "sub\\..\\..\\outside\\secret.txt",
      "main.py",
    ]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["", "", "", "", "main.py"]
    check readFile(rec / "files" / "main.py") == "print(1)\n"
    check not anyFileHolds(rec, SecretText)
    check readFile(outside / "secret.txt") == SecretText

  test "a link as a part below files/ is not followed, to read or to write":
    let root = scratch("link")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let rec = root / "rec"
    createDir(rec / "files")
    createSymlink(outside, rec / "files" / "linked")
    createSymlink(outside / "secret.txt", rec / "files" / "file-link.txt")
    createSymlink(outside, rec / "carried")
    writeFile(rec / "paths.json", $(%*[
      "linked/secret.txt", "files/linked/secret.txt", "file-link.txt",
      "carried/secret.txt"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["", "", "", ""]
    check recordingFileOf(rec, "linked/secret.txt") == ""
    check recordingFileOf(rec, "file-link.txt") == ""
    check plainFileBelow(rec, "carried/secret.txt") == ""
    check newRecordingFile(rec, "linked/new.txt") == ""
    check not writeRecordingFile(rec, "linked/new.txt", "written\n")
    check not fileExists(outside / "new.txt")
    check readFile(outside / "secret.txt") == SecretText

  test "files/ itself as a link is not followed":
    let root = scratch("files-link")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let rec = root / "rec"
    createDir(rec)
    createSymlink(outside, rec / "files")
    writeFile(rec / "paths.json", $(%*["secret.txt"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @[""]
    check not writeRecordingFile(rec, "new.txt", "written\n")
    check not fileExists(outside / "new.txt")

  test "the path list itself as a link is replaced, not written through":
    let root = scratch("list-link")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let rec = root / "rec"
    createDir(rec)
    createSymlink(outside / "secret.txt", rec / "paths.json")
    normalizeRecordingPathList(rec)
    check readFile(outside / "secret.txt") == SecretText
    check not symlinkExists(rec / "paths.json")
    check listed(rec).len == 0

  test "a file the recording has already is never replaced":
    let root = scratch("kept")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "files" / "main.py", "kept\n")
    writeFile(rec / "main.py", "carried\n")
    writeFile(rec / "paths.json", $(%*["main.py", "files/main.py"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["main.py", "main.py"]
    check readFile(rec / "files" / "main.py") == "kept\n"
    check not writeRecordingFile(rec, "main.py", "replaced\n")
    check readFile(rec / "files" / "main.py") == "kept\n"
    check newRecordingFile(rec, "main.py") == ""

  test "a drive path and a UNC path are text: nothing is opened at them":
    let root = scratch("windows")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "paths.json", $(%*[
      "C:\\Users\\dev\\main.c", "C:main.c", "\\\\host\\share\\main.c",
      "//host/share/main.c"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["", "", "", ""]
    check not dirExists(rec / "files")

  test "entries keep their places, an empty one included":
    let root = scratch("places")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "a.py", "a\n")
    writeFile(rec / "b.py", "b\n")
    writeFile(rec / "paths.json", $(%*["a.py", "", "../x", "b.py"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a.py", "", "", "b.py"]

  test "an event stream named through a .. part is refused like any other path":
    let root = scratch("event-dotdot")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.bin", "events\n")
    writeFile(rec / "paths.json", $(%*["../../x/trace.bin", "trace.bin"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["", "trace.bin"]

  test "the materialized layout's list is rewritten under both names":
    let root = scratch("legacy")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "a.py", "a\n")
    writeFile(rec / "trace_paths.json", $(%*["a.py", "../a.py"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a.py", ""]
    check parseJson(readFile(rec / "trace_paths.json")) == %*["a.py", ""]

suite "copies into a recording":
  test "a tree is copied without its links":
    let root = scratch("tree")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let source = root / "source"
    createDir(source / "sub")
    writeFile(source / "trace.ct", "container\n")
    writeFile(source / "sub" / "main.c", "int main;\n")
    createSymlink(outside / "secret.txt", source / "file-link.txt")
    createSymlink(outside, source / "dir-link")
    let dest = root / "dest"
    copyRecordingTree(source, dest)
    check readFile(dest / "trace.ct") == "container\n"
    check readFile(dest / "sub" / "main.c") == "int main;\n"
    check not fileExists(dest / "file-link.txt")
    check not symlinkExists(dest / "file-link.txt")
    check not dirExists(dest / "dir-link")
    check not anyFileHolds(dest, SecretText)

  test "a pipe is not opened, in a tree or as a single file":
    let root = scratch("fifo")
    defer: removeDir(root)
    let source = root / "source"
    createDir(source)
    check mkfifo(cstring(source / "pipe.c"), Mode(0o600)) == 0
    let dest = root / "dest"
    copyRecordingTree(source, dest)
    check not fileExists(dest / "pipe.c")
    check not copyPlainFile(source / "pipe.c", root / "copy.c")
    check not isPlainFile(source / "pipe.c")

  test "a file the destination has already is kept":
    let root = scratch("tree-kept")
    defer: removeDir(root)
    let source = root / "source"
    createDir(source)
    writeFile(source / "a.c", "from the recording\n")
    let dest = root / "dest"
    createDir(dest)
    writeFile(dest / "a.c", "kept\n")
    copyRecordingTree(source, dest)
    check readFile(dest / "a.c") == "kept\n"

  test "a tree that is a link is not copied":
    let root = scratch("tree-link")
    defer: removeDir(root)
    let outside = plantOutside(root)
    createSymlink(outside, root / "source")
    copyRecordingTree(root / "source", root / "dest")
    check not anyFileHolds(root / "dest", SecretText)

  test "a link in the destination is not written through":
    let root = scratch("dest-link")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let source = root / "source"
    createDir(source)
    writeFile(source / "secret.txt", "from the recording\n")
    let dest = root / "dest"
    createDir(dest)
    createSymlink(outside / "secret.txt", dest / "secret.txt")
    copyRecordingTree(source, dest)
    check readFile(outside / "secret.txt") == SecretText

  test "a single file is copied only when it is plain and nothing is there":
    let root = scratch("single")
    defer: removeDir(root)
    let outside = plantOutside(root)
    createSymlink(outside / "secret.txt", root / "symbols.json")
    check not copyPlainFile(root / "symbols.json", root / "copy.json")
    check not fileExists(root / "copy.json")
    writeFile(root / "plain.json", "plain\n")
    writeFile(root / "there.json", "there\n")
    check not copyPlainFile(root / "plain.json", root / "there.json")
    check readFile(root / "there.json") == "there\n"
    check copyPlainFile(root / "plain.json", root / "new.json")
    check readFile(root / "new.json") == "plain\n"

  test "a payload alias is written only below files/, never replacing":
    let root = scratch("alias")
    defer: removeDir(root)
    let outside = plantOutside(root)
    let rec = root / "rec"
    createDir(rec / "payload")
    writeFile(rec / "payload" / "trace.bin", "events\n")
    createDir(rec / "files" / "kept")
    writeFile(rec / "files" / "kept" / "trace.bin", "kept\n")
    writeFile(rec / "paths.json", $(%*[
      outside / "trace.bin", "../trace.bin", "../outside/trace.bin",
      "sub/trace.bin", "kept/trace.bin", "other.bin"]))
    writePayloadAliases(rec, rec / "payload" / "trace.bin")
    check not fileExists(outside / "trace.bin")
    check not fileExists(root / "trace.bin")
    check readFile(rec / "files" / "sub" / "trace.bin") == "events\n"
    check readFile(rec / "files" / "kept" / "trace.bin") == "kept\n"
    check not fileExists(rec / "files" / "other.bin")

suite "an own record run keeps the sources it read":
  test "its sources are copied into files/, and are found there by the reader":
    let root = scratch("own")
    defer: removeDir(root)
    let project = root / "project"
    createDir(project / "src")
    writeFile(project / "src" / "main.nr", "fn main() {}\n")
    writeFile(project / "src" / "other.nr", "fn other() {}\n")
    writeFile(project / "Nargo.toml", "[package]\n")
    writeFile(root / "escape.nr", SecretText)
    let rec = root / "rec"
    createDir(rec)
    let paths = @[project / "src" / "main.nr", "src/other.nr", "../escape.nr"]
    storeOwnRecordingSources(paths, rec, project, projectFolderToo = true)
    # The reader's own rule (`selfContainedSourcePayloadCandidates`) finds
    # each source the run read below `files/`.
    for source in [project / "src" / "main.nr", project / "src" / "other.nr"]:
      var found = false
      for candidate in selfContainedSourcePayloadCandidates(source, project):
        if fileExists(rec / "files" / candidate):
          check readFile(rec / "files" / candidate) == readFile(source)
          found = true
      check found
    check recordingFileOf(rec,
      recordingPathName(project / "Nargo.toml", absoluteAsName = true)).len > 0
    check not anyFileHolds(rec, SecretText)

  test "a copy already in files/ is kept":
    let root = scratch("own-kept")
    defer: removeDir(root)
    let project = root / "project"
    createDir(project)
    writeFile(project / "main.py", "new\n")
    let rec = root / "rec"
    let name = recordingPathName(project / "main.py", absoluteAsName = true)
    createDir((rec / "files" / name).parentDir)
    writeFile(rec / "files" / name, "recorded\n")
    storeOwnRecordingSources(@[project / "main.py"], rec, project)
    check readFile(rec / "files" / name) == "recorded\n"

suite "a recording's container, event stream and manifest are plain files":
  test "a container that is a link, or a pipe, is not found":
    let root = scratch("shape")
    defer: removeDir(root)
    let outside = root / "outside"
    createDir(outside)
    writeFile(outside / "real.ct", "\xC0\xDE\x72\xAC\xE2 stand-in container")
    let rec = root / "rec"
    createDir(rec)
    createSymlink(outside / "real.ct", rec / "trace.ct")
    createSymlink(outside / "real.ct", rec / "other.ct")
    check findCtFileInFolder(rec) == ""
    check mkfifo(cstring(rec / "pipe.ct"), Mode(0o600)) == 0
    check findCtFileInFolder(rec) == ""
    createSymlink(outside / "real.ct", rec / "trace.bin")
    check findMaterializedTraceEventFile(rec) == ""

  test "a linked folder is not looked into for a recording":
    let root = scratch("shape-descend")
    defer: removeDir(root)
    let other = root / "other-recording"
    createDir(other)
    writeFile(other / "trace.ct", "\xC0\xDE\x72\xAC\xE2 stand-in container")
    let rec = root / "rec"
    createDir(rec)
    createSymlink(other, rec / "trace-1")
    check detectTraceFolderShape(rec, allowSession = false).kind ==
      TraceShapeMissing
    # The control: the same container in a real folder is found.
    createDir(rec / "trace-2")
    writeFile(rec / "trace-2" / "trace.ct", readFile(other / "trace.ct"))
    check detectTraceFolderShape(rec, allowSession = false).kind ==
      TraceShapeCtfs
