## The compile-time DEEP path of incremental selection: the test-catalog reader
## (`parseBodyHashCatalog` / `loadBodyHashCatalog`) and the two engine entry
## points that consume it, `decideByCatalog` and `decideTiered`.
##
## When a test binary reports a compile-time deep hash (`bodyHash`) for a test,
## the engine decides that test from the hash alone — no trace, no source
## hashing. When it does not, the engine must fall back to the runtime shallow
## path. This suite pins the contract both halves rest on:
##
##   * the reader accepts BOTH documented catalog shapes (a flat
##     `{testId: bodyHash}` object and a `{"tests": [{name, bodyHash}]}` list),
##     treats an empty hash as ABSENT, and refuses anything it cannot read as a
##     trustworthy mapping instead of dropping it;
##   * `decideByCatalog` skips ONLY when the recorded and current deep hashes
##     are equal for a deterministic test, and re-runs (or runs fresh) in every
##     other case — a missing baseline, a missing hash, a non-deterministic test;
##   * `decideTiered` takes the deep path exactly when the catalog reports a hash
##     for the test (without touching the trace), and is otherwise the plain
##     shallow `decide`.
##
## A wrong answer in either direction is a defect: a deep-path skip that should
## have been a re-run hides a changed test, and a needless shallow fallback
## costs a trace the catalog made unnecessary.

import std/[unittest, os, options, strutils, tables, times]
import results

import engine        # decideByCatalog, decideTiered, recordBodyHash, the catalog API
import m0_three_funcs_trace

const
  fixturesDir = currentSourcePath().parentDir / "fixtures"
  threeFuncsFixture = fixturesDir / "m0_three_funcs"
  relSourcePath = "fixtures/m0_three_funcs/src/three_funcs.rb"
  testId = "suite::case"

var counter = 0

proc freshDir(prefix: string): string =
  inc counter
  let stamp = (epochTime() * 1_000_000.0).int64
  result = getTempDir() / (prefix & $stamp & "_" & $counter)
  createDir(result)

proc makeSourceRoot(): string =
  ## A temp source tree holding the fixture program at the path its recording
  ## names (the engine resolves recorded absolute paths under the source root).
  result = freshDir("ct_catalog_src_")
  let dst = result / relSourcePath
  createDir(dst.parentDir)
  copyFile(threeFuncsFixture / "src" / "three_funcs.rb", dst)

proc catalogOf(pairs: openArray[(string, string)]): BodyHashCatalog =
  result = initBodyHashCatalog()
  for (id, h) in pairs:
    result.entries[id] = h

proc missingTraceDir(): string =
  ## A trace path that does not exist: a decision that consults the trace from
  ## here can only fail safe, so a skip proves the trace was never read.
  getTempDir() / ("ct_catalog_no_trace_" & $getCurrentProcessId()) / "absent"

let trace = threeFuncsTraceDir()

suite "test catalog reader — the two accepted shapes":

  test "the flat {testId: bodyHash} shape maps every reported hash":
    let parsed = parseBodyHashCatalog("""{"a::x": "h1", "a::y": "h2"}""")
    require parsed.isOk
    check parsed.value.bodyHashFor("a::x") == some("h1")
    check parsed.value.bodyHashFor("a::y") == some("h2")
    check parsed.value.hasBodyHash("a::x")
    check not parsed.value.hasBodyHash("a::unlisted")
    check parsed.value.bodyHashFor("a::unlisted").isNone

  test "an empty hash in the flat shape is treated as absent":
    let parsed = parseBodyHashCatalog("""{"a::x": "h1", "a::y": ""}""")
    require parsed.isOk
    check parsed.value.hasBodyHash("a::x")
    check not parsed.value.hasBodyHash("a::y")
    check parsed.value.bodyHashFor("a::y").isNone

  test "a non-string hash in the flat shape is refused, not silently dropped":
    check parseBodyHashCatalog("""{"a::x": 42}""").isErr
    check parseBodyHashCatalog("""{"a::x": "h1", "a::y": null}""").isErr
    check parseBodyHashCatalog("""{"a::x": ["h1"]}""").isErr

  test "the --list-json shape (a tests array of name/bodyHash entries) is read":
    let parsed = parseBodyHashCatalog("""{"tests": [
      {"name": "a::x", "bodyHash": "h1"},
      {"name": "a::y", "suite": "a", "file": "a.nim", "line": 3, "bodyHash": "h2"}
    ]}""")
    require parsed.isOk
    check parsed.value.bodyHashFor("a::x") == some("h1")
    check parsed.value.bodyHashFor("a::y") == some("h2")

  test "list entries without a non-empty bodyHash are omitted":
    let parsed = parseBodyHashCatalog("""{"tests": [
      {"name": "a::empty", "bodyHash": ""},
      {"name": "a::none"},
      {"name": "a::real", "bodyHash": "h3"}
    ]}""")
    require parsed.isOk
    check not parsed.value.hasBodyHash("a::empty")
    check not parsed.value.hasBodyHash("a::none")
    check parsed.value.bodyHashFor("a::real") == some("h3")

  test "a catalog that cannot be read as a trustworthy mapping is an error":
    check parseBodyHashCatalog("{not json").isErr
    check parseBodyHashCatalog("""["a::x"]""").isErr
    check parseBodyHashCatalog("""{"tests": {"a::x": "h1"}}""").isErr
    check parseBodyHashCatalog("""{"tests": ["a::x"]}""").isErr
    check parseBodyHashCatalog("""{"tests": [{"bodyHash": "h1"}]}""").isErr
    check parseBodyHashCatalog("""{"tests": [{"name": 7, "bodyHash": "h1"}]}""").isErr
    check parseBodyHashCatalog("""{"tests": [{"name": "a::x", "bodyHash": 1}]}""").isErr

  test "loadBodyHashCatalog reads a catalog file and refuses a missing one":
    let dir = freshDir("ct_catalog_file_")
    let path = dir / "catalog.json"
    writeFile(path, """{"a::x": "h1"}""")
    let loaded = loadBodyHashCatalog(path)
    require loaded.isOk
    check loaded.value.bodyHashFor("a::x") == some("h1")
    check loadBodyHashCatalog(dir / "no-such-catalog.json").isErr

suite "decideByCatalog — deciding from the compile-time deep hash":

  test "recordBodyHash stores the deep hash without any trace":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1")
    require cache.entries.hasKey(testId)
    check cache.entries[testId].bodyHash == "deep-1"
    check cache.entries[testId].deps.len == 0
    check cache.entries[testId].deterministic

  test "an unchanged deep hash skips":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1")
    let d = decideByCatalog(testId, catalogOf({testId: "deep-1"}), cache)
    check d.kind == idSkipUnchanged

  test "a changed deep hash re-runs and names the test":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1")
    let d = decideByCatalog(testId, catalogOf({testId: "deep-2"}), cache)
    require d.kind == idRerunChanged
    check d.changedFuncs == @[testId]

  test "a test the catalog reports no hash for runs fresh, never skips":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1")
    let d = decideByCatalog(testId, catalogOf({"other::case": "deep-1"}), cache)
    check d.kind == idRunFresh

  test "a test with no cache entry runs fresh":
    let d = decideByCatalog(testId, catalogOf({testId: "deep-1"}), initCache())
    check d.kind == idRunFresh

  test "a non-deterministic test re-runs even when its deep hash is unchanged":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1", deterministic = false)
    let d = decideByCatalog(testId, catalogOf({testId: "deep-1"}), cache)
    check d.kind == idRerunNonDeterministic

  test "an entry recorded without a deep hash cannot be proven unchanged":
    # Recorded by the shallow path only: there is no deep baseline to compare
    # the catalog's hash against, so the deep path must re-run.
    var cache = initCache()
    cache.entries[testId] = CachedTest(deepHash: "shallow-root", deps: @[],
      deterministic: true, bodyHash: "")
    let d = decideByCatalog(testId, catalogOf({testId: "deep-1"}), cache)
    check d.kind == idRerunChanged
    check isRerun(d)

suite "decideTiered — deep when the catalog reports a hash, shallow otherwise":

  test "a reported hash takes the deep path and never consults the trace":
    var cache = initCache()
    recordBodyHash(cache, testId, "deep-1")
    let catalog = catalogOf({testId: "deep-1"})
    # The trace dir does not exist: the shallow path could only fail safe here.
    let d = decideTiered(testId, catalog, missingTraceDir(), "/", cache)
    check d.kind == idSkipUnchanged
    let changed = decideTiered(testId, catalogOf({testId: "deep-2"}),
      missingTraceDir(), "/", cache)
    check changed.kind == idRerunChanged

  test "without a reported hash the decision is exactly the shallow decide":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, trace, root).isOk
    let empty = initBodyHashCatalog()
    let tiered = decideTiered(testId, empty, trace, root, cache)
    check tiered.kind == idSkipUnchanged
    check tiered.kind == decide(testId, trace, root, cache).kind
    # A catalog that reports hashes for OTHER tests only changes nothing here.
    let others = catalogOf({"other::case": "deep-9"})
    check decideTiered(testId, others, trace, root, cache).kind == idSkipUnchanged

  test "the shallow fallback still re-runs on an executed-function edit":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, testId, trace, root).isOk
    let path = root / relSourcePath
    writeFile(path, readFile(path).replace("  1 + 1", "  1 + 2"))
    let d = decideTiered(testId, initBodyHashCatalog(), trace, root, cache)
    require d.kind == idRerunChanged
    check d.changedFuncs == @["used_a"]
