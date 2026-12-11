## The engine's skip/re-run decision and the two hashes it is made from.
##
## `decide` may skip a test ONLY when the test is deterministic, its trace is
## readable, and every function it executed still hashes as it did when it was
## recorded. Everything else is a re-run: a non-deterministic test, a trace whose
## `.ct` bundle has gone, a dependency whose source can no longer be read. This
## suite pins those fail-safes against a real recording (the `m0_three_funcs`
## CTFS `.ct` of a small Ruby program), and pins the documented hashing rules
## the comparison rests on:
##
##   * the shallow hash ignores trailing whitespace and CR (CRLF and LF sources
##     hash identically) but NOT indentation, which is part of the body in
##     indentation-structured languages;
##   * an empty body (a missing function) hashes to the reserved `"missing"`
##     value, which no real body can produce;
##   * the deep hash is order-independent over the executed set and includes
##     each function's NAME, so two functions with identical bodies stay
##     distinct;
##   * `isRerun` is true for every decision except `idSkipUnchanged`.
##
## A hashing rule that is too lax turns an edit into a false skip; one that is
## too strict re-runs on edits that cannot matter.

import std/[unittest, os, strutils, tables, times]
import results

import engine        # decide, record, shallowHash, deepHash, isRerun, ...
import m0_three_funcs_trace

const
  fixturesDir = currentSourcePath().parentDir / "fixtures"
  threeFuncsFixture = fixturesDir / "m0_three_funcs"
  relSourcePath = "fixtures/m0_three_funcs/src/three_funcs.rb"
  testId = "fixture::three_funcs"

var counter = 0

proc freshDir(prefix: string): string =
  inc counter
  let stamp = (epochTime() * 1_000_000.0).int64
  result = getTempDir() / (prefix & $stamp & "_" & $counter)
  createDir(result)

proc makeSourceRoot(): string =
  ## A temp source tree holding the fixture program at the path its recording
  ## names (the engine resolves recorded absolute paths under the source root).
  result = freshDir("ct_decide_src_")
  let dst = result / relSourcePath
  createDir(dst.parentDir)
  copyFile(threeFuncsFixture / "src" / "three_funcs.rb", dst)

proc copyOfTrace(): string =
  ## A private copy of the recording, so a test can damage it without touching
  ## the one the other tests share.
  result = freshDir("ct_decide_trace_") / "trace"
  copyDir(threeFuncsTraceDir(), result)

suite "shallow hash normalization":

  test "CRLF and LF sources hash identically":
    check shallowHash("def f\r\n  1 + 1\r\nend") == shallowHash("def f\n  1 + 1\nend")
    check shallowHash("def f\r\n  1 + 1\r\nend\r\n") ==
      shallowHash("def f\n  1 + 1\nend")

  test "trailing whitespace is not significant":
    check shallowHash("def f   \n  1 + 1\t\nend ") == shallowHash("def f\n  1 + 1\nend")
    check shallowHash("def f\n  1 + 1\nend\n\n") == shallowHash("def f\n  1 + 1\nend")

  test "leading indentation is significant":
    check shallowHash("def f\n  1 + 1\nend") != shallowHash("def f\n    1 + 1\nend")
    check shallowHash("def f\n  1 + 1\nend") != shallowHash("def f\n1 + 1\nend")

  test "comments and inner blank lines are significant":
    check shallowHash("def f\n  1 + 1\nend") != shallowHash("def f\n  # note\n  1 + 1\nend")
    check shallowHash("def f\n  1 + 1\nend") != shallowHash("def f\n\n  1 + 1\nend")

  test "an empty or whitespace-only body hashes to the reserved \"missing\" value":
    check shallowHash("") == "missing"
    check shallowHash("   \n\t\n") == "missing"
    check shallowHash("\r\n") == "missing"
    check shallowHash("x") != "missing"
    check shallowHash("def f\n  1 + 1\nend") != "missing"

suite "deep hash":

  test "is independent of the order the executed functions are listed in":
    check deepHash(@[("a", "1"), ("b", "2"), ("c", "3")]) ==
      deepHash(@[("c", "3"), ("a", "1"), ("b", "2")])

  test "keeps two functions with identical bodies apart by name":
    check deepHash(@[("used_a", "h")]) != deepHash(@[("used_b", "h")])
    check deepHash(@[("f", "h"), ("g", "k")]) != deepHash(@[("f", "k"), ("g", "h")])

  test "changes when a function is added to or removed from the set":
    let base = deepHash(@[("f", "h"), ("g", "k")])
    check deepHash(@[("f", "h")]) != base
    check deepHash(@[("f", "h"), ("g", "k"), ("h", "m")]) != base

suite "isRerun":

  test "every decision except a skip means the test runs":
    check isRerun(runFresh())
    check isRerun(rerunChanged(@["f"]))
    check isRerun(rerunNonDeterministic())
    check isRerun(rerunFailSafe("missing trace"))
    check not isRerun(skipUnchanged())

suite "decide — fail-safes over a recorded trace":

  test "an unchanged executed set skips":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, threeFuncsTraceDir(), root).isOk
    let d = decide(testId, threeFuncsTraceDir(), root, cache)
    check d.kind == idSkipUnchanged
    check not isRerun(d)

  test "a test recorded as non-deterministic re-runs although nothing changed":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, threeFuncsTraceDir(), root,
      deterministic = false).isOk
    let d = decide(testId, threeFuncsTraceDir(), root, cache)
    check d.kind == idRerunNonDeterministic
    check isRerun(d)

  test "a trace whose .ct bundle is gone re-runs fail-safe":
    let root = makeSourceRoot()
    let trace = copyOfTrace()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, trace, root).isOk
    require decide(testId, trace, root, cache).kind == idSkipUnchanged
    # Remove the bundle but keep the metadata sidecar, so the trace dir still
    # names its backend: the decision must not be taken against a trace it
    # cannot see, even though the source is unchanged.
    removeFile(trace / ThreeFuncsBundleName)
    require fileExists(trace / "trace_metadata.json")
    let d = decide(testId, trace, root, cache)
    check d.kind == idRerunFailSafe
    check isRerun(d)

  test "a trace dir that no longer exists re-runs fail-safe":
    let root = makeSourceRoot()
    let trace = copyOfTrace()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, trace, root).isOk
    removeDir(trace)
    check decide(testId, trace, root, cache).kind == idRerunFailSafe

  test "a deleted source file re-runs and names every executed function":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, threeFuncsTraceDir(), root).isOk
    removeFile(root / relSourcePath)
    let d = decide(testId, threeFuncsTraceDir(), root, cache)
    require d.kind == idRerunChanged
    check d.changedFuncs == @["main", "used_a", "used_b"]

  test "re-indenting an executed function's body re-runs it":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, threeFuncsTraceDir(), root).isOk
    let path = root / relSourcePath
    writeFile(path, readFile(path).replace("  2 + 2", "    2 + 2"))
    let d = decide(testId, threeFuncsTraceDir(), root, cache)
    require d.kind == idRerunChanged
    check d.changedFuncs == @["used_b"]

  test "trailing whitespace or CRLF line endings alone do not re-run":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, threeFuncsTraceDir(), root).isOk
    let path = root / relSourcePath
    writeFile(path, readFile(path).replace("\n", "  \r\n"))
    check decide(testId, threeFuncsTraceDir(), root, cache).kind == idSkipUnchanged

suite "decide — where a recorded source path is looked up":

  test "a recorded absolute path resolves under an empty source root, the current directory":
    # The recording names `/fixtures/m0_three_funcs/src/three_funcs.rb`. The
    # engine drops the leading separator and looks the file up under the source
    # root, so an empty root means the current directory, not the filesystem
    # root. Looked up at `/fixtures/...` the file would be missing at record and
    # at decide time alike, and an edit would go unnoticed.
    let root = makeSourceRoot()
    let previous = getCurrentDir()
    setCurrentDir(root)
    try:
      var cache = initCache(root / "cache.json")
      require record(cache, testId, threeFuncsTraceDir(), "").isOk
      for dep in cache.entries[testId].deps:
        checkpoint dep.fn.name
        check dep.shallow != shallowHash("")
      check decide(testId, threeFuncsTraceDir(), "", cache).kind == idSkipUnchanged
      let path = root / relSourcePath
      writeFile(path, readFile(path).replace("  1 + 1", "  1 + 2"))
      let d = decide(testId, threeFuncsTraceDir(), "", cache)
      require d.kind == idRerunChanged
      check d.changedFuncs == @["used_a"]
    finally:
      setCurrentDir(previous)
