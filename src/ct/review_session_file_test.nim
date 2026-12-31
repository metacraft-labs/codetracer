## The file `ct` hands an agent session to the review window with
## (`review_session.writeResolvedReviewSession`), on the real file system.
## Lane: `ct-cli-units`.

import std/[json, os, sequtils, strutils, unittest]
import review_session
import ../common/private_dir
when defined(posix):
  from std/posix import umask, Mode, RLimit, getrlimit, setrlimit, signal, SIG_IGN, SIG_DFL
  var RLIMIT_FSIZE {.importc, header: "<sys/resource.h>".}: cint
  var SIGXFSZ {.importc, header: "<signal.h>".}: cint

let scratch = createPrivateDir("ct-review-session-test-", getTempDir())

proc folder(name: string): string =
  result = scratch / name
  createDir(result)

proc session(text: string): JsonNode =
  %*{"state": "resolved", "messages": [{"role": "user", "text": text}]}

suite "the file of a resolved review session":
  test "it holds the session, in a directory of its own":
    let place = folder("own")
    let path = writeResolvedReviewSession(session("one ä"), place)
    check parseFile(path) == session("one ä")
    check path.parentDir.parentDir == place
    check path.parentDir.extractFilename.startsWith(ReviewSessionDirPrefix)
    check toSeq(walkDir(path.parentDir)).len == 1

  test "the directory and the file are the user's alone":
    when defined(posix):
      # With a umask that takes nothing away, so the modes are the call's own.
      let place = folder("modes")
      let before = umask(Mode(0))
      let path = writeResolvedReviewSession(session("one"), place)
      discard umask(before)
      check getFilePermissions(path.parentDir) == {fpUserRead, fpUserWrite, fpUserExec}
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}
    else:
      echo "    NOT SHOWN: on this system the directory has the access list of its parent"
      skip()

  test "every session has a name of its own, two at once too":
    let place = folder("two")
    let first = writeResolvedReviewSession(session("first"), place)
    let second = writeResolvedReviewSession(session("second"), place)
    check first.parentDir != second.parentDir
    check parseFile(first) == session("first")
    check parseFile(second) == session("second")
    check first != place / ReviewSessionDirPrefix & $getCurrentProcessId() & ".json"

  test "what is already in the place stays as it is":
    when defined(posix):
      let place = folder("there")
      let other = folder("other")
      writeFile(other / "kept", "kept")
      let name = ReviewSessionDirPrefix & $getCurrentProcessId()
      createSymlink(other / "kept", place / name & ".json")
      createSymlink(other, place / name)
      let path = writeResolvedReviewSession(session("one"), place)
      check parseFile(path) == session("one")
      check readFile(other / "kept") == "kept"
      check toSeq(walkDir(other)).len == 1
    else: skip()

  test "a new file is written to no name that is taken":
    when defined(posix):
      let place = folder("taken")
      writeFile(place / "kept", "kept")
      createSymlink(place / "kept", place / "link")
      createSymlink(place / "absent", place / "dangling")
      for name in ["kept", "link", "dangling"]:
        checkpoint(name)
        expect OSError: writeNewPrivateFile(place / name, "new")
      check readFile(place / "kept") == "kept"
      check not fileExists(place / "absent")
    else: skip()

  test "a session that cannot be written whole is no file":
    when defined(posix):
      let place = folder("short")
      var before: RLimit
      check getrlimit(RLIMIT_FSIZE, before) == 0
      var few = before
      few.rlim_cur = 10
      signal(SIGXFSZ, SIG_IGN)
      check setrlimit(RLIMIT_FSIZE, few) == 0
      let path = writeResolvedReviewSession(session("one"), place)
      check setrlimit(RLIMIT_FSIZE, before) == 0
      signal(SIGXFSZ, SIG_DFL)
      check path == ""
      check toSeq(walkDir(place)).len == 0
    else: skip()

  test "no session, or no place for it, is no file":
    check writeResolvedReviewSession(nil, folder("none")) == ""
    check toSeq(walkDir(folder("none"))).len == 0
    check writeResolvedReviewSession(session("one"), scratch / "absent") == ""

removeDir(scratch)
