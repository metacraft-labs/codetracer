## session_own_test.nim — a session folder is own only when every member is
## (`session_import.sessionIsOwn`).
##
## A member is own when the record command registered it on this machine
## (`trace_index.markOwnRecording`); one member that is not own makes the
## whole session not own.
##
## REAL: the trace index in the lane's scratch CODETRACER_HOME (refused
## otherwise, before anything is written).

import std/[os, unittest]
import ../../common/[trace_index, types, lang, paths, ct_home_test_guard]
import session_import

requireIsolatedCodetracerHome([("the trace index", DB_PATHS[0])])

let root = getTempDir() / ("ct-session-own-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc member(name: string; own: bool): string =
  ## A member recording folder, registered in the index; marked own when
  ## `own`.
  result = root / name
  createDir(result)
  writeFile(result / "trace.ct", "member " & name)
  let id = trace_index.newID(test = false)
  discard trace_index.recordTrace(
    id, program = "/tmp/" & name, args = @[], compileCommand = "", env = "",
    workdir = "/tmp", lang = LangNoir, sourceFolders = "",
    lowLevelFolder = "", outputFolder = result, test = false,
    imported = false, shellID = -1, rrPid = -1, exitCode = 0,
    calltrace = true, calltraceMode = CalltraceMode.FullRecord)
  if own:
    markOwnRecording(id, result, test = false)

proc session(paths: varargs[string]): SessionManifestInfo =
  result.manifestPath = root / "session.toml"
  for p in paths:
    result.traces.add SessionTraceEntry(path: p)

suite "a session is own only when every member is":
  test "every member recorded here: the session is own":
    let a = member("own-a", own = true)
    let b = member("own-b", own = true)
    check sessionIsOwn(session(a, b))
    # A member named by its container file counts as its folder.
    check sessionIsOwn(session(a / "trace.ct", b))

  test "one member registered but not recorded here: not own":
    let a = member("mixed-a", own = true)
    let b = member("mixed-b", own = false)
    check not sessionIsOwn(session(a, b))
    check not sessionIsOwn(session(b, a))

  test "a member the index does not know: not own":
    let a = member("known-a", own = true)
    let unknown = root / "unknown"
    createDir(unknown)
    check not sessionIsOwn(session(a, unknown))

  test "a member that is not there: not own":
    let a = member("there-a", own = true)
    check not sessionIsOwn(session(a, root / "missing" / "x"))

  test "a session with no members: not own":
    check not sessionIsOwn(session())

removeDir(root)
