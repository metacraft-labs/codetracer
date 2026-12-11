## The store's reader sets, the read-file inputs that feed them, and the
## content-hash file signal that consults them.
##
## The CTFS store keeps, per executed function and per read file, the SET of
## tests that executed or read it. Suite-level invalidation turns a changed
## function or file into "re-run exactly these readers", so the set must name
## each reader once and must be encoded the same way however the record-time
## data listed it: the store is compared byte for byte (an incremental update
## must equal a fresh build of the same state), and a reader listed twice must
## not make two equal states encode differently.
##
## A read file is checked by mtime (the default) or by content hash. In hash
## mode the caller supplies both the current hash and the hash recorded for the
## file; a file the caller has no recorded hash for has no baseline to prove it
## unchanged, so its readers re-run. Only equal current and recorded hashes
## leave the readers alone.
##
## Read files reach the store from a native recording's accessed-file
## projection, which the extractor documents as a de-duplicated, path-sorted
## set: the order the recorder happened to log the files in must not leak into
## the dependency set.
##
## The daemon holds one store across requests. The store carries its own
## keep-in-memory intent flag, documented to mirror the daemon's mode: set for a
## daemon that never flushes, clear for one that flushes to its backing file.
## Seeding replaces the store, and the flag must survive that.

import std/[unittest, options, os, sets, tables]
import results

import engine        # CachedDep, ExecutedFunction
import ctfs_store    # buildStore, StoreTest, key64, functionKey, shallowEntryOf, fileEntryOf
import invalidation  # FileSignal, InvalidationResult, foldFileInvalidation
import daemon        # initDaemon, seed, DaemonMode
import native_readfiles  # readFileDepsNative, NativeReadFilesFile

proc dep(name, file: string; defLine: int; shallow: string): CachedDep =
  CachedDep(fn: ExecutedFunction(name: name, file: file, defLine: defLine),
            shallow: shallow)

const
  ReaderName = "suite::reads_config"
  OtherName = "suite::reads_nothing"
  ConfigPath = "data/config.json"

let
  reader = key64(ReaderName)
  other = key64(OtherName)
  parseFn = dep("parse", "lib/parse.py", 3, "shPARSE")
  renderFn = dep("render", "lib/render.py", 9, "shRENDER")

proc storeOf(tests: seq[StoreTest]): CtfsStore =
  let built = buildStore(tests)
  doAssert built.isOk, "buildStore failed: " & built.error
  built.value

proc readerTest(deps: seq[CachedDep];
                readFiles: seq[tuple[path: string, mtime: int64]]): StoreTest =
  StoreTest(testId: reader, testName: ReaderName, rootHash: "root-reader",
            deps: deps, readFiles: readFiles)

proc otherTest(): StoreTest =
  StoreTest(testId: other, testName: OtherName, rootHash: "root-other",
            deps: @[renderFn], readFiles: @[])

proc emptyResult(): InvalidationResult =
  InvalidationResult(
    rerun: initHashSet[uint64](),
    changedFunctions: initHashSet[uint64](),
    changedFiles: initHashSet[uint64](),
    reasons: initTable[uint64, set[InvalidationReason]]())

proc hashSignal(current, recorded: Option[string]): FileSignal =
  ## A content-hash signal that reports `current` and `recorded` for the config
  ## file and nothing for any other path.
  let cur = current
  let rec = recorded
  FileSignal(
    byHash: true,
    currentMtime: nil,
    currentHash: proc(path: string): Option[string] {.gcsafe.} =
      (if path == ConfigPath: cur else: none(string)),
    recordedHash: proc(path: string): Option[string] {.gcsafe.} =
      (if path == ConfigPath: rec else: none(string)))

suite "CTFS store: reader sets":

  test "a reader listed twice is one member of the reverse set":
    let once = storeOf(@[
      readerTest(@[parseFn, renderFn], @[(path: ConfigPath, mtime: 7'i64)]),
      otherTest()])
    let twice = storeOf(@[
      readerTest(@[parseFn, renderFn, parseFn],
                 @[(path: ConfigPath, mtime: 7'i64),
                   (path: ConfigPath, mtime: 7'i64)]),
      otherTest()])

    let parseEntry = twice.shallowEntryOf(functionKey(parseFn.fn))
    require parseEntry.isOk and parseEntry.value.isSome
    check parseEntry.value.get.testIds == @[reader]

    let configEntry = twice.fileEntryOf(key64(ConfigPath))
    require configEntry.isOk and configEntry.value.isSome
    check configEntry.value.get.testIds == @[reader]

    # Two listings of the same state encode to the same bytes.
    check twice.shallowReverse == once.shallowReverse
    check twice.fileReverse == once.fileReverse
    check twice.serialize() == once.serialize()

  test "a function shared by two tests lists both readers, each once":
    let store = storeOf(@[
      readerTest(@[parseFn, renderFn, renderFn], @[]),
      otherTest()])
    let renderEntry = store.shallowEntryOf(functionKey(renderFn.fn))
    require renderEntry.isOk and renderEntry.value.isSome
    var expected = @[reader, other]
    if expected[0] > expected[1]: swap(expected[0], expected[1])
    check renderEntry.value.get.testIds == expected

suite "file invalidation by content hash":

  setup:
    let store = storeOf(@[
      readerTest(@[parseFn], @[(path: ConfigPath, mtime: 7'i64)]),
      otherTest()])

  test "a read file with no recorded hash re-runs its readers":
    var r = emptyResult()
    require foldFileInvalidation(store, hashSignal(some("h1"), none(string)), r).isOk
    check reader in r.rerun
    check other notin r.rerun
    check key64(ConfigPath) in r.changedFiles
    check irReadFileChanged in r.reasons.getOrDefault(reader)

  test "a read file whose current hash cannot be taken re-runs its readers":
    var r = emptyResult()
    require foldFileInvalidation(store, hashSignal(none(string), some("h1")), r).isOk
    check reader in r.rerun
    check key64(ConfigPath) in r.changedFiles

  test "a different hash re-runs the readers and an equal one does not":
    var changed = emptyResult()
    require foldFileInvalidation(store, hashSignal(some("h2"), some("h1")), changed).isOk
    check reader in changed.rerun
    check other notin changed.rerun

    var unchanged = emptyResult()
    require foldFileInvalidation(store, hashSignal(some("h1"), some("h1")), unchanged).isOk
    check unchanged.rerun.len == 0
    check unchanged.changedFiles.len == 0

suite "daemon: the held store's keep-in-memory intent":

  test "seeding keeps the store's intent in step with the daemon's mode":
    let tests = @[readerTest(@[parseFn], @[(path: ConfigPath, mtime: 7'i64)]),
                  otherTest()]

    var held = initDaemon(dmDaemon)
    check held.store.keepInMemory
    require held.seed(tests).isOk
    check held.store.keepInMemory

    let backingDir = getTempDir() / ("ct_store_intent_" & $getCurrentProcessId())
    removeDir(backingDir)
    var flushed = initDaemon(dmFile, backingPath = backingDir / "store.bin")
    check not flushed.store.keepInMemory
    require flushed.seed(tests).isOk
    check not flushed.store.keepInMemory
    check fileExists(backingDir / "store.bin")
    removeDir(backingDir)

suite "native read-file extraction: the set is path-sorted":

  test "files logged out of order come back sorted by path":
    let traceDir = getTempDir() / ("ct_native_reads_order_" & $getCurrentProcessId())
    removeDir(traceDir)
    createDir(traceDir)
    writeFile(traceDir / NativeReadFilesFile, """
{ "reads": [
    { "path": "/data/zeta.csv", "source": "file", "statSize": 3, "statMTime": 30 },
    { "path": "/data/alpha.json", "source": "file", "statSize": 1, "statMTime": 10 },
    { "path": "/data/mid.txt", "statSize": 2, "statMTime": 20 },
    { "path": "/data/alpha.json", "source": "file", "statSize": 1, "statMTime": 10 }
] }
""")
    let reads = readFileDepsNative(traceDir)
    removeDir(traceDir)
    require reads.isOk
    var paths: seq[string]
    for rf in reads.value: paths.add rf.path
    check paths == @["/data/alpha.json", "/data/mid.txt", "/data/zeta.csv"]
