## Where `importTrace` puts a recording, and what it copies there
## (`storage_and_import.chooseRecordingFolder`, `copyRecordingPayload`), on
## recordings planted in a scratch folder. A file a planted recording points
## at outside itself is a stand-in in the same scratch folder, and the tests
## check that it was neither read into the recording nor written.

import std/[json, os, strutils, unittest]
import ./storage_and_import
import ./recording_paths

proc scratch(name: string): string =
  result = getTempDir() / ("ct-recording-import-" & name & "-" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result)

const SecretText = "stand-in for a file outside the recording\n"

var idCounter = 0
proc nextId(): string =
  inc idCounter
  "01900000-0000-7000-8000-" & align($idCounter, 12, '0')

const RecordedId = "01900000-0000-7000-8000-0000000000aa"

proc anyFileHolds(folder, text: string): bool =
  if not dirExists(folder):
    return false
  for path in walkDirRec(folder):
    if readFile(path) == text:
      return true

proc listed(recording: string): seq[string] =
  for node in parseJson(readFile(recording / "paths.json")):
    result.add node.getStr()

suite "the folder a recording is registered in":
  test "with an id from the caller, the recording stays where it is":
    let t = chooseRecordingFolder("/store", RecordedId, "/rec", "/rec",
                                  RecordedId, "/rec/trace.ct", nextId)
    check t.folder == "/rec"
    check not t.copyIn

  test "its own canonical id names its folder in the store":
    let root = scratch("own-id")
    defer: removeDir(root)
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "trace.ct", nextId)
    check t.id == RecordedId
    check t.folder == root / "store" / RecordedId
    check t.copyIn

  test "an id that is not a canonical UUIDv7 never names a folder":
    let root = scratch("bad-id")
    defer: removeDir(root)
    let planted = repeat("../", 10) & "tmp/xx"
    check planted.len == 36
    for recorded in [planted, "", "NOT-A-UUID", RecordedId.toUpperAscii]:
      let t = chooseRecordingFolder(root / "store", "", root / "rec",
        root / "rec", recorded, root / "rec" / "trace.ct", nextId)
      check t.id != recorded
      check t.folder.parentDir == root / "store"
      check ".." notin t.folder

  test "another recording's folder is never written into":
    let root = scratch("taken")
    defer: removeDir(root)
    createDir(root / "rec")
    writeFile(root / "rec" / "trace.ct", "this container\n")
    createDir(root / "store" / RecordedId)
    writeFile(root / "store" / RecordedId / "trace.ct", "another container\n")
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "trace.ct", nextId)
    check t.id != RecordedId
    check t.folder != root / "store" / RecordedId
    check t.copyIn

  test "a link in the store by that name is not used":
    let root = scratch("taken-link")
    defer: removeDir(root)
    createDir(root / "rec")
    writeFile(root / "rec" / "trace.ct", "this container\n")
    createDir(root / "elsewhere")
    writeFile(root / "elsewhere" / "trace.ct", "this container\n")
    createDir(root / "store")
    createSymlink(root / "elsewhere", root / "store" / RecordedId)
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "trace.ct", nextId)
    check t.folder != root / "store" / RecordedId
    check t.copyIn

  test "the same recording imported again uses its folder":
    let root = scratch("again")
    defer: removeDir(root)
    createDir(root / "rec")
    writeFile(root / "rec" / "trace.ct", "this container\n")
    createDir(root / "store" / RecordedId)
    writeFile(root / "store" / RecordedId / "trace.ct", "this container\n")
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "trace.ct", nextId)
    check t.id == RecordedId
    check t.folder == root / "store" / RecordedId
    # What the recording carries is added (never over a file there).
    check t.copyIn

  test "a container named otherwise is compared with the stored trace.ct":
    let root = scratch("again-named")
    defer: removeDir(root)
    createDir(root / "rec")
    writeFile(root / "rec" / "server.ct", "this container\n")
    createDir(root / "store" / RecordedId)
    writeFile(root / "store" / RecordedId / "trace.ct", "this container\n")
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "server.ct", nextId,
      storedName = "trace.ct")
    check t.id == RecordedId
    let other = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "server.ct", nextId)
    check other.id != RecordedId

  test "one size, other bytes: another recording, a new id":
    let root = scratch("same-size")
    defer: removeDir(root)
    createDir(root / "rec")
    writeFile(root / "rec" / "trace.ct", "this container\n")
    createDir(root / "store" / RecordedId)
    writeFile(root / "store" / RecordedId / "trace.ct", "that container\n")
    let t = chooseRecordingFolder(root / "store", "", root / "rec",
      root / "rec", RecordedId, root / "rec" / "trace.ct", nextId)
    check t.id != RecordedId
    check t.folder != root / "store" / RecordedId

  test "the source folder under another spelling is used in place":
    let root = scratch("linked-spelling")
    defer: removeDir(root)
    let folder = root / "store" / RecordedId
    createDir(folder)
    writeFile(folder / "server.ct", "this container\n")
    createSymlink(folder, root / "latest")
    # The store has no trace.ct: only the folder's sameness keeps it.
    let t = chooseRecordingFolder(root / "store", "", root / "latest",
      root / "latest", RecordedId, root / "latest" / "server.ct", nextId,
      storedName = "trace.ct")
    check t.id == RecordedId
    check not t.copyIn

  test "a recording already in its place in the store is registered there":
    let root = scratch("in-place")
    defer: removeDir(root)
    let folder = root / "store" / RecordedId
    createDir(folder)
    writeFile(folder / "trace.ct", "this container\n")
    let t = chooseRecordingFolder(root / "store", "", folder, folder,
      RecordedId, folder / "trace.ct", nextId)
    check t.folder == folder
    check not t.copyIn

proc plantRecording(root: string): string =
  ## A recording whose folder holds links to a stand-in outside it.
  let outside = root / "outside"
  createDir(outside)
  writeFile(outside / "secret.txt", SecretText)
  result = root / "rec"
  createDir(result / "files" / "src")
  createDir(result / "rr")
  writeFile(result / "trace.ct", "container\n")
  writeFile(result / "files" / "src" / "main.c", "int main;\n")
  createSymlink(outside / "secret.txt", result / "files" / "src" / "linked.c")
  createSymlink(outside, result / "files" / "linked-dir")
  createSymlink(outside / "secret.txt", result / "rr" / "linked-event")
  createSymlink(outside / "secret.txt", result / "symbols.json")
  createSymlink(outside / "secret.txt", result / "macro_sourcemap_x.json")
  createSymlink(outside / "secret.txt", result / "paths.json")

suite "what an import copies into the recording's folder":
  test "a recording's links are not followed into the copy":
    let root = scratch("links")
    defer: removeDir(root)
    let rec = plantRecording(root)
    let output = root / "out"
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check readFile(output / "trace.ct") == "container\n"
    check readFile(output / "files" / "src" / "main.c") == "int main;\n"
    check not anyFileHolds(output, SecretText)
    check not fileExists(output / "symbols.json")
    check not fileExists(output / "macro_sourcemap_x.json")
    check not dirExists(output / "files" / "linked-dir")
    # No link is copied either, as a link (`copyDir` would keep them).
    for path in [output / "rr" / "linked-event", output / "files" / "src" / "linked.c",
                 output / "files" / "linked-dir", output / "symbols.json",
                 output / "paths.json"]:
      check not symlinkExists(path)

  test "the plain files beside the container are copied":
    let root = scratch("plain")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "rr")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "rr" / "events", "rr trace\n")
    writeFile(rec / "symbols.json", "{}\n")
    writeFile(rec / "macro_sourcemap_x.json", "[]\n")
    let output = root / "out"
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check readFile(output / "rr" / "events") == "rr trace\n"
    check readFile(output / "symbols.json") == "{}\n"
    check readFile(output / "macro_sourcemap_x.json") == "[]\n"

  test "a container that is a link is refused":
    let root = scratch("container-link")
    defer: removeDir(root)
    let rec = plantRecording(root)
    removeFile(rec / "trace.ct")
    createSymlink(root / "outside" / "secret.txt", rec / "trace.ct")
    expect IOError:
      copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
        outputFolder: root / "out", ctPath: rec / "trace.ct", copyIn: true))
    check not anyFileHolds(root / "out", SecretText)

  test "without an own record run, nothing is read from the disk":
    let root = scratch("not-own")
    defer: removeDir(root)
    let outside = root / "outside"
    createDir(outside)
    writeFile(outside / "main.c", SecretText)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.ct", "container\n")
    let paths = @[outside / "main.c", "../outside/main.c"]
    writeFile(rec / "paths.json", $(%paths))
    let output = root / "out"
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true,
      paths: paths, workdir: rec, ownRecording: false))
    check not dirExists(output / "files")
    check not anyFileHolds(output, SecretText)
    check listed(output) == @["", ""]

  test "an own record run keeps the sources it read, beside a files/ it has":
    let root = scratch("own")
    defer: removeDir(root)
    let project = root / "project"
    createDir(project / "app")
    createDir(project / "shared")
    writeFile(project / "app" / "main.py", "main\n")
    writeFile(project / "shared" / "helpers.py", "helpers\n")
    let rec = root / "rec"
    createDir(rec / "files" / "bundled")
    writeFile(rec / "files" / "bundled" / "lib.nim", "bundled\n")
    writeFile(rec / "trace.ct", "container\n")
    # Spelt as the recorded program reported it: `/` would resolve the `..`.
    let helpers = project & "/app/../shared/helpers.py"
    let paths = @[project / "app" / "main.py", helpers]
    writeFile(rec / "paths.json", $(%paths))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: rec, ctPath: rec / "trace.ct", copyIn: false,
      paths: paths, workdir: project, ownRecording: true))
    check readFile(rec / "files" / "bundled" / "lib.nim") == "bundled\n"
    let mainName = recordingPathName(project / "app" / "main.py",
                                     absoluteAsName = true)
    check readFile(rec / "files" / mainName) == "main\n"
    let helpersName = recordingPathName(project / "shared" / "helpers.py",
                                        absoluteAsName = true)
    check readFile(rec / "files" / helpersName) == "helpers\n"
    # The list names the copies, the `..` path by its resolved name.
    check listed(rec) == @[mainName, helpersName]

  test "imported again, a list that names other files changes no name the folder shows":
    let root = scratch("reuse-remap")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "b.c", "theirs\n")
    writeFile(rec / "paths.json", $(%*["b.c", "a.c"]))
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a.c", "mine\n")
    writeFile(output / "paths.json", $(%*["a.c", ""]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    # Entry 0 still shows a.c; entry 1 may not show a.c a second time.
    check listed(output) == @["a.c", ""]
    check readFile(output / "files" / "a.c") == "mine\n"

  test "imported again with a list that cannot be read, the folder's list is kept":
    let root = scratch("reuse-bad-list")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "paths.json", "[\"a.c\", ")
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a.c", "mine\n")
    writeFile(output / "paths.json", $(%*["a.c"]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check listed(output) == @["a.c"]

  test "a materialized recording imported again fills its list from trace_paths.json":
    let root = scratch("reuse-materialized")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.bin", "events\n")
    writeFile(rec / "files" / "b.py", "b\n")
    writeFile(rec / "trace_paths.json", $(%*["a.py", "b.py"]))
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.bin", "events\n")
    writeFile(output / "files" / "a.py", "a\n")
    writeFile(output / "paths.json", $(%*["a.py", ""]))
    writeFile(output / "trace_paths.json", $(%*["a.py", ""]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: "", copyIn: true))
    check listed(output) == @["a.py", "b.py"]
    check readFile(output / "trace_paths.json") == readFile(output / "paths.json")

  test "a folder holding another container is refused, whatever chose it":
    let root = scratch("other-container")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.ct", "this container\n")
    let output = root / "out"
    createDir(output)
    writeFile(output / "trace.ct", "that container\n")
    expect IOError:
      copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
        outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check readFile(output / "trace.ct") == "that container\n"

  test "imported again, an rr recording adds nothing to the folder's rr trace":
    let root = scratch("reuse-rr")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "rr")
    writeFile(rec / "trace.ct", "metadata\n")
    writeFile(rec / "rr" / "extra", "theirs\n")
    let output = root / "store" / RecordedId
    createDir(output / "rr")
    writeFile(output / "trace.ct", "metadata\n")
    writeFile(output / "rr" / "events", "mine\n")
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check not fileExists(output / "rr" / "extra")
    check readFile(output / "rr" / "events") == "mine\n"

  test "an own run copies no device or pipe it lists":
    let root = scratch("own-device")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.ct", "container\n")
    let paths = @["/dev/null"]
    writeFile(rec / "paths.json", $(%paths))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: rec, ctPath: rec / "trace.ct", copyIn: false,
      paths: paths, workdir: root, ownRecording: true))
    check not fileExists(rec / "files" / "dev" / "null")
    check listed(rec) == @[""]

  test "a materialized recording's links are not followed into the copy":
    let root = scratch("materialized")
    defer: removeDir(root)
    createDir(root / "outside")
    writeFile(root / "outside" / "secret.txt", SecretText)
    let rec = root / "rec"
    createDir(rec)
    createSymlink(root / "outside" / "secret.txt", rec / "trace.bin")
    createSymlink(root / "outside" / "secret.txt", rec / "trace_metadata.json")
    writeFile(rec / "trace_paths.json", "[]")
    let output = root / "out"
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: "", copyIn: true))
    check not anyFileHolds(output, SecretText)
    check not symlinkExists(output / "trace.bin")
    check not fileExists(output / "trace.bin")
    check fileExists(output / "trace_paths.json")

  test "an absolute path below the folder the recording was read from names its copy":
    let root = scratch("read-from")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "a.c", "a\n")
    writeFile(rec / "paths.json", $(%*[rec / "files" / "a.c"]))
    let output = root / "store" / "out"
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check listed(output) == @["a.c"]

  test "imported again over a list with no entries, the recording's names are taken":
    let root = scratch("reuse-empty-list")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "b.c", "theirs b\n")
    writeFile(rec / "paths.json", $(%*["a.c", "b.c"]))
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a.c", "mine\n")
    writeFile(output / "paths.json", "[]")
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check listed(output) == @["a.c", "b.c"]
    check readFile(output / "files" / "a.c") == "mine\n"

  test "imported again over an older build's list of paths, its files keep their entries":
    let root = scratch("reuse-raw-list")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec)
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "paths.json", $(%*["a/x.c", "/a/x.c"]))
    let output = root / "store" / RecordedId
    createDir(output / "files" / "a")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a" / "x.c", "mine\n")
    # An older build listed the path itself, not its name below files/.
    writeFile(output / "paths.json", $(%*["", "/a/x.c"]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    # Entry 1 still shows the file; entry 0 may not show it a second time.
    check listed(output) == @["", "a/x.c"]

  test "imported again with a list of its own that cannot be read, nothing is filled into it":
    let root = scratch("reuse-bad-stored")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "b.c", "theirs\n")
    writeFile(rec / "paths.json", $(%*["b.c"]))
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "paths.json", "[\"a.c\", ")
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    # The folder's list is not replaced by the incoming one: it lists nothing.
    check listed(output).len == 0

  test "imported again with only the older list name, the folder's list is kept":
    let root = scratch("reuse-legacy-name")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "b.c", "theirs\n")
    writeFile(rec / "paths.json", $(%*["b.c", "a.c"]))
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a.c", "mine\n")
    writeFile(output / "trace_paths.json", $(%*["a.c"]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    # The incoming list is not copied over the one the folder has.
    check listed(output)[0] == "a.c"

  test "a first import of a recording with only the older list name lists its files":
    let root = scratch("first-legacy-list")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "a.c", "a\n")
    writeFile(rec / "trace_paths.json", $(%*["a.c"]))
    let output = root / "store" / RecordedId
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check listed(output) == @["a.c"]

  test "imported again, an rr link in the folder is not written through":
    let root = scratch("reuse-rr-link")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "rr")
    writeFile(rec / "trace.ct", "metadata\n")
    writeFile(rec / "rr" / "extra", "theirs\n")
    let elsewhere = root / "elsewhere"
    createDir(elsewhere)
    let output = root / "store" / RecordedId
    createDir(output)
    writeFile(output / "trace.ct", "metadata\n")
    # A link to a folder that is not there yet: `dirExists` does not see it.
    createSymlink(elsewhere / "rr-target", output / "rr")
    # The import goes on without the rr trace; it does not fail at the link.
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check not dirExists(elsewhere / "rr-target")
    check symlinkExists(output / "rr")

  test "a recording imported again adds what it carries, over nothing there":
    let root = scratch("reuse")
    defer: removeDir(root)
    let rec = root / "rec"
    createDir(rec / "files")
    writeFile(rec / "trace.ct", "container\n")
    writeFile(rec / "files" / "a.c", "new\n")
    let output = root / "store" / RecordedId
    createDir(output / "files")
    writeFile(output / "trace.ct", "container\n")
    writeFile(output / "files" / "a.c", "kept\n")
    writeFile(rec / "files" / "b.c", "added\n")
    writeFile(rec / "paths.json", $(%*["a.c", "b.c"]))
    writeFile(output / "paths.json", $(%*["a.c", ""]))
    copyRecordingPayload(RecordingCopy(sourceFolder: rec, traceFolder: rec,
      outputFolder: output, ctPath: rec / "trace.ct", copyIn: true))
    check readFile(output / "files" / "a.c") == "kept\n"
    check readFile(output / "files" / "b.c") == "added\n"
    check readFile(output / "trace.ct") == "container\n"
    # The list is taken anew from the recording: b.c is shown now.
    check listed(output) == @["a.c", "b.c"]
