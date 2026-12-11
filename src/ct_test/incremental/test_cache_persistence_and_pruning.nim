## The incremental cache on disk: `saveCache` / `loadCache`, the schema-version
## gate, `pruneCache` and the determinism marking (`markNonDeterministic`).
##
## The cache is what carries a test's baseline from one `ct test --incremental`
## process to the next, so every field the engine decides from has to survive
## the round trip exactly:
##
##   * a test marked non-deterministic must still be marked after a restart —
##     otherwise its next decision is made from hashes and can skip;
##   * the compile-time deep hash (`bodyHash`) must survive, or the deep path
##     loses its baseline and degrades to needless re-runs;
##   * a file written under ANOTHER schema version (older or newer) must be
##     ignored as a whole — treated as an empty cache, so everything re-runs —
##     never partially trusted;
##   * a missing file is a first run (an empty cache), but content that cannot
##     be read as a cache is an error rather than a guess.
##
## `pruneCache` must drop exactly the tests that are no longer live, report them,
## and persist the result; a pruned test then runs fresh. `markNonDeterministic`
## refuses a test that was never recorded and can be cleared again.
##
## The recorded entries come from the real `m0_three_funcs` recording (a CTFS
## `.ct` of a small Ruby program), so the dependency sets persisted here are the
## ones the engine actually extracts.

import std/[unittest, os, json, strutils, tables, times]
import results

import engine        # IncrementalCache, saveCache, loadCache, pruneCache, ...
import m0_three_funcs_trace

const
  fixturesDir = currentSourcePath().parentDir / "fixtures"
  threeFuncsFixture = fixturesDir / "m0_three_funcs"
  relSourcePath = "fixtures/m0_three_funcs/src/three_funcs.rb"

var counter = 0

proc freshDir(prefix: string): string =
  inc counter
  let stamp = (epochTime() * 1_000_000.0).int64
  result = getTempDir() / (prefix & $stamp & "_" & $counter)
  createDir(result)

proc makeSourceRoot(): string =
  ## A temp source tree holding the fixture program at the path its recording
  ## names (the engine resolves recorded absolute paths under the source root).
  result = freshDir("ct_cache_src_")
  let dst = result / relSourcePath
  createDir(dst.parentDir)
  copyFile(threeFuncsFixture / "src" / "three_funcs.rb", dst)

proc withVersion(cacheFile: string; version: JsonNode) =
  ## Rewrite a saved cache file's schema version in place (`nil` removes it),
  ## leaving every entry as it was written.
  var root = parseJson(readFile(cacheFile))
  if version.isNil:
    root.delete("version")
  else:
    root["version"] = version
  writeFile(cacheFile, $root)

let trace = threeFuncsTraceDir()

proc savedCacheFile(): string =
  ## A cache file holding one recorded test, as `saveCache` writes it.
  let root = makeSourceRoot()
  var cache = initCache(root / "cache.json")
  doAssert record(cache, "t::a", trace, root).isOk
  doAssert saveCache(cache).isOk
  doAssert loadCache(cache.path).value.entries.len == 1
  cache.path

proc cacheOf(dir: string; ids: openArray[string]): IncrementalCache =
  ## A cache bound to `dir` holding a deep-hash-only entry per id.
  result = initCache(dir / "cache.json")
  for id in ids:
    recordBodyHash(result, id, "deep-" & id)

suite "incremental cache — persistence across processes":

  test "save then load round-trips every recorded field":
    let root = makeSourceRoot()
    var cache = initCache(root / "state" / "cache.json")
    require record(cache, "t::shallow", trace, root).isOk
    require record(cache, "t::both", trace, root, deterministic = false,
      bodyHash = "deep-2").isOk
    recordBodyHash(cache, "t::deep", "deep-1")
    require saveCache(cache).isOk
    check fileExists(cache.path)

    let loaded = loadCache(cache.path)
    require loaded.isOk
    check loaded.value.path == cache.path
    check loaded.value.entries.len == 3
    for id in ["t::shallow", "t::both", "t::deep"]:
      require loaded.value.entries.hasKey(id)
      let got = loaded.value.entries[id]
      let want = cache.entries[id]
      check got.deepHash == want.deepHash
      check got.deps == want.deps
      check got.deterministic == want.deterministic
      check got.bodyHash == want.bodyHash
    check loaded.value.entries["t::shallow"].deps.len == 3
    check not loaded.value.entries["t::both"].deterministic
    check loaded.value.entries["t::both"].bodyHash == "deep-2"
    check loaded.value.entries["t::deep"].bodyHash == "deep-1"

  test "a non-deterministic marking still forces a re-run after a reload":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, "t::flaky", trace, root).isOk
    require markNonDeterministic(cache, "t::flaky").isOk
    require saveCache(cache).isOk
    let loaded = loadCache(cache.path)
    require loaded.isOk
    # Nothing changed in the source, so only the marking can force the re-run.
    let d = decide("t::flaky", trace, root, loaded.value)
    check d.kind == idRerunNonDeterministic

  test "a reloaded deep hash still decides the deep path":
    let dir = freshDir("ct_cache_deep_")
    var cache = initCache(dir / "cache.json")
    recordBodyHash(cache, "t::deep", "deep-1")
    require saveCache(cache).isOk
    let loaded = loadCache(cache.path)
    require loaded.isOk
    var catalog = initBodyHashCatalog()
    catalog.entries["t::deep"] = "deep-1"
    check decideByCatalog("t::deep", catalog, loaded.value).kind == idSkipUnchanged

suite "incremental cache — schema version gate":

  test "a cache written by a newer schema is ignored, not trusted":
    let path = savedCacheFile()
    withVersion(path, newJInt(CacheVersion + 1))
    let loaded = loadCache(path)
    require loaded.isOk
    check loaded.value.entries.len == 0
    check loaded.value.path == path

  test "a cache written by an older schema is ignored, not trusted":
    let path = savedCacheFile()
    withVersion(path, newJInt(CacheVersion - 1))
    let loaded = loadCache(path)
    require loaded.isOk
    check loaded.value.entries.len == 0

  test "a cache with no version, or a non-integer one, is ignored":
    let unversioned = savedCacheFile()
    withVersion(unversioned, nil)
    check loadCache(unversioned).value.entries.len == 0
    let stringVersion = savedCacheFile()
    withVersion(stringVersion, newJString($CacheVersion))
    check loadCache(stringVersion).value.entries.len == 0

  test "every test re-runs against an ignored cache":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, "t::a", trace, root).isOk
    require saveCache(cache).isOk
    check decide("t::a", trace, root, loadCache(cache.path).value).kind ==
      idSkipUnchanged
    withVersion(cache.path, newJInt(CacheVersion + 1))
    check decide("t::a", trace, root, loadCache(cache.path).value).kind ==
      idRunFresh

suite "incremental cache — reading what is on disk":

  test "a missing cache file is an empty cache bound to its path":
    let path = freshDir("ct_cache_missing_") / "nested" / "cache.json"
    let loaded = loadCache(path)
    require loaded.isOk
    check loaded.value.entries.len == 0
    check loaded.value.path == path

  test "content that cannot be read as a cache is an error":
    let dir = freshDir("ct_cache_bad_")
    let v = $CacheVersion
    let cases = [
      "{not json",
      "[1, 2]",
      "{\"version\": " & v & "}",
      "{\"version\": " & v & ", \"tests\": []}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deps\": []}}}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deepHash\": \"h\"}}}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deepHash\": \"h\", \"deps\": {}}}}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deepHash\": \"h\", \"deps\": [{\"name\": \"f\"}]}}}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deepHash\": \"h\", \"deps\": [], \"deterministic\": \"no\"}}}",
      "{\"version\": " & v & ", \"tests\": {\"t\": {\"deepHash\": \"h\", \"deps\": [], \"bodyHash\": 5}}}"]
    for i, content in cases:
      let path = dir / ("cache_" & $i & ".json")
      writeFile(path, content)
      let loaded = loadCache(path)
      checkpoint "content: " & content
      check loaded.isErr

  test "an entry written without the optional fields defaults to deterministic":
    let dir = freshDir("ct_cache_defaults_")
    let path = dir / "cache.json"
    writeFile(path, "{\"version\": " & $CacheVersion & ", \"tests\": {\"t\": " &
      "{\"deepHash\": \"h\", \"deps\": [{\"name\": \"f\", \"file\": \"f.rb\", " &
      "\"defLine\": 3, \"shallow\": \"s\"}]}}}")
    let loaded = loadCache(path)
    require loaded.isOk
    let entry = loaded.value.entries["t"]
    check entry.deterministic
    check entry.bodyHash == ""
    check entry.deps == @[CachedDep(
      fn: ExecutedFunction(name: "f", file: "f.rb", defLine: 3), shallow: "s")]

suite "pruneCache":

  test "removes exactly the tests that are no longer live and reports them sorted":
    let dir = freshDir("ct_prune_")
    var cache = cacheOf(dir, ["t::b", "t::keep", "t::a"])
    let removed = pruneCache(cache, ["t::keep", "t::never-recorded"])
    check removed == @["t::a", "t::b"]
    check cache.entries.len == 1
    check cache.entries.hasKey("t::keep")
    check not cache.entries.hasKey("t::never-recorded")

  test "the pruned cache is persisted":
    let dir = freshDir("ct_prune_persist_")
    var cache = cacheOf(dir, ["t::gone", "t::keep"])
    require saveCache(cache).isOk
    discard pruneCache(cache, ["t::keep"])
    let loaded = loadCache(cache.path)
    require loaded.isOk
    check loaded.value.entries.len == 1
    check loaded.value.entries.hasKey("t::keep")
    check not loaded.value.entries.hasKey("t::gone")

  test "a pruned test runs fresh and pruning again removes nothing":
    let dir = freshDir("ct_prune_fresh_")
    var cache = cacheOf(dir, ["t::gone", "t::keep"])
    check pruneCache(cache, ["t::keep"]) == @["t::gone"]
    check decide("t::gone", trace, "/", cache).kind == idRunFresh
    check pruneCache(cache, ["t::keep"]).len == 0
    check cache.entries.hasKey("t::keep")

suite "determinism marking":

  test "a test that was never recorded cannot be marked":
    var cache = initCache()
    check markNonDeterministic(cache, "t::unknown").isErr
    check markNonDeterministic(cache, "t::unknown", deterministic = true).isErr
    check not cache.entries.hasKey("t::unknown")

  test "a marked test always re-runs and clearing the mark restores the skip":
    let root = makeSourceRoot()
    var cache = initCache(root / "cache.json")
    require record(cache, "t::a", trace, root).isOk
    check decide("t::a", trace, root, cache).kind == idSkipUnchanged
    require markNonDeterministic(cache, "t::a").isOk
    check not cache.entries["t::a"].deterministic
    check decide("t::a", trace, root, cache).kind == idRerunNonDeterministic
    require markNonDeterministic(cache, "t::a", deterministic = true).isOk
    check cache.entries["t::a"].deterministic
    check decide("t::a", trace, root, cache).kind == idSkipUnchanged
