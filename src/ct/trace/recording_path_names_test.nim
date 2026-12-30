## An absolute path from a recording used as a name: the rule
## `recording_paths.AbsolutePathsAsNames` turns on or off. With it, the path
## stands for the name its root-stripped spelling gives below `files/`, and
## only for that; without it, it is refused.
##
## Each rule is checked both ways by passing `absoluteAsName`, and the
## default by the constant; the files a planted list points at outside the
## recording are stand-ins in the test's scratch folder.

import std/[json, os, unittest]
import ./recording_paths

proc scratch(name: string): string =
  result = getTempDir() / ("ct-recording-path-names-" & name & "-" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc listed(recording: string): seq[string] =
  for node in parseJson(readFile(recording / "paths.json")):
    result.add node.getStr()

const SecretText = "stand-in for a file outside the recording\n"

suite "an absolute path from a recording, as a name":
  test "with the rule, its root is dropped, on every OS's spelling":
    for (raw, name) in [("/a/b.c", "a/b.c"), ("C:\\a\\b.c", "a/b.c"),
                        ("C:/a/b.c", "a/b.c"), ("C:b.c", "b.c"),
                        ("\\\\host\\share\\a.c", "host/share/a.c"),
                        ("//host/share/a.c", "host/share/a.c"),
                        ("\\a\\b.c", "a/b.c")]:
      check recordingPathName(raw, absoluteAsName = true) == name
      check not recordingName(raw, absoluteAsName = true).inFolder

  test "with the rule, a second drive or a .. above the root is still refused":
    for raw in ["/C:/a.c", "\\\\..\\x", "C:\\D:\\a.c", "/../a.c", "C:\\..\\a.c"]:
      check recordingPathName(raw, absoluteAsName = true) == ""
    for raw in ["/a/../b.c", "C:\\a\\..\\b.c"]:
      check recordingPathName(raw, absoluteAsName = true) == "b.c"
      check recordingName(raw, absoluteAsName = true,
                          resolveDotParts = false).name == ""

  test "without the rule, every absolute path is refused":
    for raw in ["/a/b.c", "C:\\a\\b.c", "C:/a/b.c", "C:b.c",
                "\\\\host\\share\\a.c", "//host/share/a.c", "\\a\\b.c"]:
      check recordingPathName(raw, absoluteAsName = false) == ""
      check recordingName(raw, absoluteAsName = false,
                          recordingRoot = "/a").name == ""

  test "the ruling: an absolute path from a recording is a name, by default":
    check AbsolutePathsAsNames
    check recordingPathName("/a/b.c") == "a/b.c"

  test "below the folder the recording was read from, it names the rest":
    let named = recordingName("/data/rec/src/a.c", absoluteAsName = true,
                              recordingRoot = "/data/rec/")
    check named.name == "src/a.c"
    check named.inFolder
    let beside = recordingName("/data/record/a.c", absoluteAsName = true,
                               recordingRoot = "/data/rec")
    check beside.name == "data/record/a.c"
    check not beside.inFolder
    check recordingName("C:\\data\\rec\\a.c", absoluteAsName = true,
                        recordingRoot = "C:\\data\\rec").name == "a.c"
    check recordingName("/data/rec/../x", absoluteAsName = true,
                        recordingRoot = "/data/rec").name == ""
    check recordingName("/data/rec/a.c", absoluteAsName = true,
                        recordingRoot = "rec").name == "data/rec/a.c"

suite "a recording's path list with absolute paths":
  test "an absolute path names the recording's own copy, and only that":
    let root = scratch("own-copy")
    defer: removeDir(root)
    let outside = root / "outside"
    createDir(outside)
    writeFile(outside / "main.c", SecretText)
    let rec = root / "rec"
    let name = recordingPathName(outside / "main.c", absoluteAsName = true)
    createDir((rec / "files" / name).parentDir)
    writeFile(rec / "files" / name, "the recording's copy\n")
    writeFile(outside / "gone.c", SecretText)
    writeFile(rec / "paths.json", $(%*[outside / "main.c", outside / "gone.c"]))
    normalizeRecordingPathList(rec)
    check listed(rec) == @[(if AbsolutePathsAsNames: name else: ""), ""]
    check readFile(rec / "files" / name) == "the recording's copy\n"
    let gone = recordingPathName(outside / "gone.c", absoluteAsName = true)
    check not fileExists(rec / "files" / gone)

  test "a list naming files of the folder it was read from, by absolute path":
    # `ct host` copies the folder around a `.ct` and rewrites the list in
    # the copy: an absolute entry below the folder it copied names the
    # copy's file, which is read there, inside the recording.
    let root = scratch("copied-folder")
    defer: removeDir(root)
    let original = root / "original"
    let copy = root / "copy"
    createDir(copy)
    writeFile(copy / "inventory.c", "int x;\n")
    writeFile(copy / "paths.json", $(%*[original / "inventory.c"]))
    normalizeRecordingPathList(copy, recordingRoot = original)
    if AbsolutePathsAsNames:
      check listed(copy) == @["inventory.c"]
      check readFile(copy / "files" / "inventory.c") == "int x;\n"
    else:
      check listed(copy) == @[""]
      check not dirExists(copy / "files")

suite "a .. part of a path from a recording":
  test "the ruling: resolved as text, by default":
    check ResolveDotPartsOfRecordings
    check recordingPathName("/p/app/../lib/a.py") == "p/lib/a.py"
    check recordingPathName("src/../x.c") == "x.c"
    check recordingPathName("src/../../x.c") == ""

  test "with the rule off, refused":
    check recordingName("/p/app/../lib/a.py", absoluteAsName = true,
                        resolveDotParts = false).name == ""
    check recordingName("src/../x.c", resolveDotParts = false).name == ""

  test "resolved as text, never above its root, when the rule allows it":
    for (raw, name) in [("/p/app/../lib/a.py", "p/lib/a.py"),
                        ("src/../x.c", "x.c"), ("C:\\a\\..\\b.c", "b.c"),
                        ("a/./b/../c.c", "a/c.c")]:
      check recordingName(raw, absoluteAsName = true,
                          resolveDotParts = true).name == name
    for raw in ["../x.c", "/../x.c", "a/../../x.c", "/a/../..", ".."]:
      check recordingName(raw, absoluteAsName = true,
                          resolveDotParts = true).name == ""

  test "either way, a list entry with a .. part never names a file outside":
    let root = getTempDir() / ("ct-recording-dotdot-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    writeFile(root / "secret.txt", SecretText)
    let rec = root / "rec"
    createDir(rec / "files" / "lib")
    writeFile(rec / "files" / "lib" / "a.py", "a\n")
    writeFile(rec / "paths.json", $(%*["lib/../../secret.txt", "app/../lib/a.py"]))
    normalizeRecordingPathList(rec)
    check listed(rec)[0] == ""
    check listed(rec)[1] == (if ResolveDotPartsOfRecordings: "lib/a.py" else: "")
    check readFile(root / "secret.txt") == SecretText
    for path in walkDirRec(rec):
      check readFile(path) != SecretText

suite "two paths with one name below files/":
  ## A POSIX path, a drive path, a UNC path and a relative path can all
  ## name `files/a/x.c` and still be different files: the first one listed
  ## keeps the name, so a later one never shows the first one's text.
  proc plant(name: string; entries: seq[string]): string =
    result = getTempDir() / ("ct-recording-one-name-" & name & "-" &
                             $getCurrentProcessId())
    removeDir(result)
    createDir(result / "files" / "a")
    createDir(result / "a")
    writeFile(result / "files" / "a" / "x.c", "the copy in files/\n")
    writeFile(result / "a" / "x.c", "the file beside files/\n")
    writeFile(result / "paths.json", $(%entries))

  test "an absolute path, then the relative one":
    let rec = plant("abs-first", @["/a/x.c", "a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", ""]

  test "the relative path, then an absolute one":
    let rec = plant("rel-first", @["a/x.c", "/a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", ""]

  test "two roots: a POSIX path, a drive path and a UNC path":
    let rec = plant("roots", @["/a/x.c", "C:\\a\\x.c", "\\\\a\\x.c", "c:/a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", "", "", ""]

  test "the same path listed twice keeps both places":
    let rec = plant("same", @["/a/x.c", "/a/x.c", "a/x.c", "files/a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", "a/x.c", "", ""]

  test "a list already rewritten is left as it is":
    let rec = plant("again", @["/a/x.c", "a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", ""]

  test "a path with a .. part, then the same name without one":
    let rec = plant("dot-first", @["b/../a/x.c", "a/x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", ""]

  test "a name, then a path with a .. part that resolves to it":
    let rec = plant("dot-later", @["/a/x.c", "/a/b/../x.c", "a/b/../x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", "", ""]

  test "the same path with a .. part listed twice keeps both places":
    let rec = plant("dot-same", @["a/b/../x.c", "a\\b\\..\\x.c", "./a/b/../x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", "a/x.c", "a/x.c"]

  test "one drive spelt in two cases is one root":
    let rec = plant("drive-case", @["C:\\a\\x.c", "c:/a/x.c", "c:\\a\\x.c"])
    defer: removeDir(rec)
    normalizeRecordingPathList(rec)
    check listed(rec) == @["a/x.c", "a/x.c", "a/x.c"]

  test "a second pass keeps a name that starts with files/":
    # A source recorded at /files/x.c is kept as files/files/x.c; one at
    # /x.c as files/x.c. Read again, the list must still name the two.
    let rec = plant("files-prefix", @["/files/x.c", "/x.c"])
    defer: removeDir(rec)
    createDir(rec / "files" / "files")
    writeFile(rec / "files" / "files" / "x.c", "recorded at /files/x.c\n")
    writeFile(rec / "files" / "x.c", "recorded at /x.c\n")
    normalizeRecordingPathList(rec)
    check listed(rec) == @["files/x.c", "x.c"]
    normalizeRecordingPathList(rec)
    check listed(rec) == @["files/x.c", "x.c"]

suite "a path list that cannot be read":
  test "lists nothing":
    let rec = getTempDir() / ("ct-recording-bad-list-" & $getCurrentProcessId())
    removeDir(rec)
    createDir(rec / "files")
    defer: removeDir(rec)
    writeFile(rec / "files" / "a.py", "a\n")
    writeFile(rec / "paths.json", "[\"/etc/passwd\", ")
    writeFile(rec / "trace_paths.json", "[\"a.py\"]")
    normalizeRecordingPathList(rec)
    check readFile(rec / "paths.json") == "[]"
    check readFile(rec / "trace_paths.json") == "[]"
