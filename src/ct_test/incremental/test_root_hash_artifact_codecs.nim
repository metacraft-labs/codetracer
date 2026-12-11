## The per-test root-hash artifact: the read-file fold, both codecs, the default
## artifact path and the re-decision, pinned at the places where a mistake turns
## into a false skip.
##
## The artifact (`root_hash.nim`) is all a later run has once the recording's
## in-memory state is gone: the test's root hash, its executed functions with
## the shallow hash each one had when it was recorded, the files it read, and
## whether the test is deterministic. A test is skipped only when that artifact
## says nothing the test depends on has changed, so every part of it has to
## arrive intact. This suite pins the documented behaviour that keeps it so:
##
##   * The root-hash fold keeps read files in a key space of their own. An
##     executed function and a read file that share a name and a hash must not
##     fold to the same root hash; if they did, one could stand in for the
##     other and a change would go unseen.
##   * A non-deterministic marking survives every hop: `buildArtifact`, the
##     JSON codec (writing and reading), the CTFS codec, the artifact file, and
##     the conversion back into the engine's cache entry. A caller marks a test
##     non-deterministic when its result can differ between runs, or when the
##     files it read could not be captured; losing the marking anywhere skips a
##     test that must always re-run.
##   * `redecideFromArtifact` decides from the artifact it is given: an
##     unchanged tree skips, a missing recording or source re-runs, and the
##     answer is never "no baseline, run it fresh".
##   * Each codec refuses bytes it cannot vouch for instead of reading them
##     into a baseline: the JSON codec any schema version but its own and a
##     document whose structure is malformed; the CTFS codec anything without
##     its magic, anything truncated, and the other codec's output.
##   * `defaultArtifactPath` turns any test id, including the usual
##     `suite::case`, into one safe file name directly inside the artifact
##     directory.
##   * Writing and reading report failures as errors, the default codec is
##     whichever was installed last, and an explicit codec always wins.
##
## Importing `ctfs_codec` installs the CTFS codec as the process default, so
## every test here that is about one codec passes that codec explicitly.
##
## The tests that need a real recording use the `m0_three_funcs` Ruby trace
## built by `m0_three_funcs_trace.nim`: `main` calls `used_a` and `used_b`,
## and `unused_c` is never called.

import std/[unittest, os, strutils, json, algorithm]
import results

import engine        # CachedDep, CachedTest, ExecutedFunction, IncrementalDecisionKind
import m0_three_funcs_trace
import root_hash     # the artifact, its fold, the JSON codec, the path and file I/O
import ctfs_codec    # ctfsNamespaceCodec; importing it makes it the default codec

const
  fixturesDir = currentSourcePath().parentDir / "fixtures"
  threeFuncsFixture = fixturesDir / "m0_three_funcs"
  # Where the recording says the program lives, relative to a source root.
  relSourcePath = "fixtures/m0_three_funcs/src/three_funcs.rb"
  FixtureTestId = "fixture::three_funcs"
  SampleTestId = "suite::sample"

# The m0_three_funcs recording, built once per process.
let threeFuncsTrace = threeFuncsTraceDir()

# Every directory this suite creates lives under one per-process base. It is
# cleared first, in case an earlier process with the same id left it behind,
# and removed after the suite.
let scratchBase = getTempDir() / ("ct_roothash_codecs_" & $getCurrentProcessId())
removeDir(scratchBase)
var scratchCounter = 0

proc freshDir(label: string): string =
  ## A new, empty directory for one test.
  inc scratchCounter
  result = scratchBase / (label & "_" & $scratchCounter)
  createDir(result)

proc makeSourceRoot(): string =
  ## A fresh source root holding the fixture program where the recording
  ## expects it (the engine resolves the recorded path under the source root).
  result = freshDir("src")
  let dst = result / relSourcePath
  createDir(dst.parentDir)
  copyFile(threeFuncsFixture / "src" / "three_funcs.rb", dst)

proc editFunctionBody(root, funcName, newBody: string) =
  ## Replace the one-line body of `funcName` in the fixture under `root`.
  let path = root / relSourcePath
  var lines = readFile(path).split('\n')
  for i in 0 ..< lines.len:
    if lines[i].strip() == "def " & funcName:
      doAssert i + 1 < lines.len
      lines[i + 1] = "  " & newBody
      writeFile(path, lines.join("\n"))
      return
  doAssert false, "function not found: " & funcName

proc fnDep(name, file: string; defLine: int; shallow: string): CachedDep =
  ## One executed function with the shallow hash it had when it was recorded.
  CachedDep(fn: ExecutedFunction(name: name, file: file, defLine: defLine),
            shallow: shallow)

proc depKeys(deps: seq[CachedDep]): seq[string] =
  ## The executed set as sorted strings (identity plus recorded shallow hash),
  ## so two sets compare equal whatever order a codec hands them back in.
  for d in deps:
    result.add(d.fn.name & "|" & d.fn.file & "|" & $d.fn.defLine & "|" & d.shallow)
  result.sort()

proc readFileKeys(reads: seq[ReadFileDep]): seq[string] =
  ## The read-file set as sorted `path|hash` strings.
  for rf in reads:
    result.add(rf.path & "|" & rf.hash)
  result.sort()

proc sampleArtifact(deterministic: bool): RootHashArtifact =
  ## A hand-built artifact that uses every field: three executed functions, two
  ## of which share a name but live in different files, and one read file.
  let deps = @[
    fnDep("parse", "lib/parse.rb", 3, "shallow-parse"),
    fnDep("parse", "lib/legacy/parse.rb", 7, "shallow-legacy-parse"),
    fnDep("render", "lib/render.rb", 11, "shallow-render")]
  let reads = @[ReadFileDep(path: "data/config.json", hash: "config-v1")]
  RootHashArtifact(
    testId: SampleTestId,
    rootHash: rootHashOfDepsAndReadFiles(deps, reads),
    executedFunctions: deps,
    deterministic: deterministic,
    readFiles: reads)

proc jsonWith(document, key: string; value: JsonNode): string =
  ## `document` re-serialized with its top-level `key` set to `value`.
  let node = parseJson(document)
  node[key] = value
  $node

proc jsonWithout(document, key: string): string =
  ## `document` re-serialized without its top-level `key`.
  let node = parseJson(document)
  node.delete(key)
  $node

proc refuseToEncode(a: RootHashArtifact): Result[string, string]
    {.nimcall, gcsafe.} =
  ## The encoder of a codec that cannot serialize anything.
  err("this codec cannot encode")

proc refuseToDecode(bytes: string): Result[RootHashArtifact, string]
    {.nimcall, gcsafe.} =
  ## The decoder of a codec that cannot parse anything.
  err("this codec cannot decode")

suite "root-hash artifact: read-file fold, codecs, default path and re-decision":

  # ---- The root-hash fold and the cache-entry bridge ----

  test "a read file never folds like an executed function of the same name and hash":
    # A function literally named `data.json` and a read file at `data.json`,
    # carrying the same hash string, are different dependencies. The read
    # file's key is namespaced, so the two fold to different root hashes.
    let sameHash = "0123abcd"
    let loader = fnDep("data.json", "lib/loader.rb", 4, sameHash)
    let configFile = ReadFileDep(path: "data.json", hash: sameHash)
    let functionOnly = rootHashOfDepsAndReadFiles(@[loader], @[])
    let readFileOnly = rootHashOfDepsAndReadFiles(@[], @[configFile])
    check functionOnly != readFileOnly
    check rootHashOfDeps(@[loader]) != readFileOnly
    # The same holds beside an ordinary executed function ...
    let parseFn = fnDep("parse", "lib/parse.rb", 3, "shallow-parse")
    let executesBoth = rootHashOfDepsAndReadFiles(@[parseFn, loader], @[])
    let executesOneReadsOne = rootHashOfDepsAndReadFiles(@[parseFn], @[configFile])
    check executesBoth != executesOneReadsOne
    # ... and for two tests that swap which name is a function and which is a
    # read file.
    let left = rootHashOfDepsAndReadFiles(
      @[fnDep("alpha", "x.rb", 1, "h1")], @[ReadFileDep(path: "beta", hash: "h2")])
    let right = rootHashOfDepsAndReadFiles(
      @[fnDep("beta", "x.rb", 1, "h2")], @[ReadFileDep(path: "alpha", hash: "h1")])
    check left != right

  test "fromCachedTestWithReadFiles folds read files into the root hash, and only them":
    let deps = @[fnDep("parse", "lib/parse.rb", 3, "shallow-parse"),
                 fnDep("render", "lib/render.rb", 11, "shallow-render")]
    let entry = CachedTest(deepHash: rootHashOfDeps(deps), deps: deps,
                           deterministic: false)
    let reads = @[ReadFileDep(path: "data/config.json", hash: "config-v1")]
    let withReads = fromCachedTestWithReadFiles("suite::reads", entry, reads)
    check withReads.rootHash == rootHashOfDepsAndReadFiles(deps, reads)
    check withReads.rootHash != entry.deepHash
    check readFileKeys(withReads.readFiles) == readFileKeys(reads)
    check depKeys(withReads.executedFunctions) == depKeys(deps)
    check not withReads.deterministic
    # With no read files the projection is exactly `fromCachedTest`'s.
    let noReads = fromCachedTestWithReadFiles("suite::reads", entry, @[])
    let plain = fromCachedTest("suite::reads", entry)
    check noReads.rootHash == plain.rootHash
    check noReads.readFiles.len == 0

  test "fromCachedTest and toCachedTest carry the engine entry across unchanged":
    let deps = @[fnDep("parse", "lib/parse.rb", 3, "shallow-parse"),
                 fnDep("render", "lib/render.rb", 11, "shallow-render")]
    for deterministic in [false, true]:
      checkpoint("deterministic = " & $deterministic)
      let entry = CachedTest(deepHash: "recorded-deep-hash", deps: deps,
                             deterministic: deterministic,
                             bodyHash: "catalog-body-hash")
      let a = fromCachedTest("suite::bridge", entry)
      check a.testId == "suite::bridge"
      # The recorded deep hash is carried as it is, never recomputed.
      check a.rootHash == "recorded-deep-hash"
      check depKeys(a.executedFunctions) == depKeys(deps)
      check a.deterministic == deterministic
      check a.readFiles.len == 0
      # Back into a cache entry: the marking is what `decide` reads first.
      let back = toCachedTest(a)
      check back.deepHash == "recorded-deep-hash"
      check depKeys(back.deps) == depKeys(deps)
      check back.deterministic == deterministic
      # The catalog body hash is not part of the artifact, so it comes back empty.
      check back.bodyHash.len == 0

  # ---- The codecs ----

  test "both codecs round-trip every field, with deterministic set either way":
    for codec in [provisionalJsonCodec(), ctfsNamespaceCodec()]:
      for deterministic in [false, true]:
        checkpoint(codec.name & ", deterministic = " & $deterministic)
        let a = sampleArtifact(deterministic)
        let encoded = codec.encode(a)
        require encoded.isOk
        let decoded = codec.decode(encoded.value)
        require decoded.isOk
        check decoded.value.testId == a.testId
        check decoded.value.rootHash == a.rootHash
        check decoded.value.deterministic == deterministic
        check depKeys(decoded.value.executedFunctions) == depKeys(a.executedFunctions)
        check readFileKeys(decoded.value.readFiles) == readFileKeys(a.readFiles)

  test "the JSON codec writes the deterministic flag it is given":
    let codec = provisionalJsonCodec()
    for deterministic in [false, true]:
      checkpoint("deterministic = " & $deterministic)
      let encoded = codec.encode(sampleArtifact(deterministic))
      require encoded.isOk
      let doc = parseJson(encoded.value)
      require doc.hasKey("deterministic")
      check doc["deterministic"].kind == JBool
      check doc["deterministic"].getBool() == deterministic

  test "the JSON codec reads the stored deterministic flag instead of assuming it":
    let codec = provisionalJsonCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = true))
    require encoded.isOk
    let marked = codec.decode(jsonWith(encoded.value, "deterministic", newJBool(false)))
    require marked.isOk
    check not marked.value.deterministic
    let unmarked = codec.decode(jsonWith(encoded.value, "deterministic", newJBool(true)))
    require unmarked.isOk
    check unmarked.value.deterministic

  test "the JSON codec refuses a document from a newer or an older schema version":
    let codec = provisionalJsonCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = true))
    require encoded.isOk
    let current = jsonWith(encoded.value, "version", newJInt(ArtifactSchemaVersion))
    let newer = jsonWith(encoded.value, "version", newJInt(ArtifactSchemaVersion + 1))
    let older = jsonWith(encoded.value, "version", newJInt(ArtifactSchemaVersion - 1))
    let textual = jsonWith(encoded.value, "version",
                           newJString($ArtifactSchemaVersion))
    let unversioned = jsonWithout(encoded.value, "version")
    # The current version, re-serialized the same way, still decodes: in the
    # documents below only the version differs.
    require codec.decode(current).isOk
    # A newer schema may hold fields this reader would silently drop.
    check codec.decode(newer).isErr
    # An older schema may lack fields this reader relies on.
    check codec.decode(older).isErr
    # A version that is not an integer, or none at all, is no version.
    check codec.decode(textual).isErr
    check codec.decode(unversioned).isErr

  test "the JSON codec refuses malformed and ill-typed documents":
    let codec = provisionalJsonCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = true))
    require encoded.isOk
    let good = encoded.value
    require codec.decode(good).isOk
    let refused = @[
      ("text that is not JSON", "{ this is not json"),
      ("a JSON array instead of an object", "[]"),
      ("deterministic stored as a string",
       jsonWith(good, "deterministic", newJString("false"))),
      ("no testId", jsonWithout(good, "testId")),
      ("no rootHash", jsonWithout(good, "rootHash")),
      ("no executedFunctions", jsonWithout(good, "executedFunctions")),
      ("executedFunctions stored as an object",
       jsonWith(good, "executedFunctions", newJObject())),
      ("an executed function that is not an object",
       jsonWith(good, "executedFunctions", parseJson("""["parse"]"""))),
      ("an executed function without its file, line or shallow hash",
       jsonWith(good, "executedFunctions", parseJson("""[{"name": "parse"}]"""))),
      ("readFiles stored as a string",
       jsonWith(good, "readFiles", newJString("data/config.json"))),
      ("a read file without its hash",
       jsonWith(good, "readFiles", parseJson("""[{"path": "data/config.json"}]""")))]
    for (label, document) in refused:
      checkpoint("refused document: " & label)
      check codec.decode(document).isErr

  test "the JSON codec accepts a document without its optional fields":
    let codec = provisionalJsonCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = false))
    require encoded.isOk
    # A document written before read files were recorded has no `readFiles`.
    let noReads = codec.decode(jsonWithout(encoded.value, "readFiles"))
    require noReads.isOk
    check noReads.value.readFiles.len == 0
    check not noReads.value.deterministic
    # Without `deterministic`, the documented default (deterministic) applies.
    let noFlag = codec.decode(jsonWithout(encoded.value, "deterministic"))
    require noFlag.isOk
    check noFlag.value.deterministic

  test "the JSON codec writes the same bytes whatever order the executed set is in":
    let codec = provisionalJsonCodec()
    let a = sampleArtifact(deterministic = true)
    var reordered = a
    reordered.executedFunctions.reverse()
    require reordered.executedFunctions[0].fn.file != a.executedFunctions[0].fn.file
    let inOrder = codec.encode(a)
    let outOfOrder = codec.encode(reordered)
    require inOrder.isOk
    require outOfOrder.isOk
    check inOrder.value == outOfOrder.value

  test "the CTFS codec refuses bytes that do not start with its magic":
    let codec = ctfsNamespaceCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = true))
    require encoded.isOk
    require codec.decode(encoded.value).isOk
    # Flip one bit in each leading magic byte. Everything after the magic is
    # left intact, so only the magic tells these bytes from a valid artifact.
    for i in 0 ..< 4:
      checkpoint("corrupted byte " & $i)
      var corrupted = encoded.value
      corrupted[i] = char(ord(corrupted[i]) xor 0x20)
      check codec.decode(corrupted).isErr

  test "the CTFS codec refuses empty, short and truncated input":
    let codec = ctfsNamespaceCodec()
    let encoded = codec.encode(sampleArtifact(deterministic = true))
    require encoded.isOk
    let whole = encoded.value
    check codec.decode("").isErr
    check codec.decode(whole[0 ..< 3]).isErr
    check codec.decode(whole[0 ..< whole.len div 2]).isErr
    check codec.decode(whole[0 ..< whole.len - 1]).isErr

  test "neither codec mistakes the other codec's bytes for its own":
    let a = sampleArtifact(deterministic = false)
    let jsonCodec = provisionalJsonCodec()
    let namespaceCodec = ctfsNamespaceCodec()
    let jsonBytes = jsonCodec.encode(a)
    let namespaceBytes = namespaceCodec.encode(a)
    require jsonBytes.isOk
    require namespaceBytes.isOk
    check namespaceCodec.decode(jsonBytes.value).isErr
    check jsonCodec.decode(namespaceBytes.value).isErr

  # ---- The default path, file I/O and the default codec ----

  test "the default artifact path turns any test id into one safe file name":
    let root = "workspace" / "project"
    let artifactDir = root / DefaultArtifactDir
    # The usual `suite::case` id. A ':' is not allowed in a Windows file name
    # (NTFS reads it as a stream separator), so each one becomes '_'.
    let suiteCase = defaultArtifactPath("suite::case", root)
    check suiteCase.parentDir == artifactDir
    check suiteCase.extractFilename == "suite__case" & ArtifactExt
    check ':' notin suiteCase.extractFilename
    # Path separators and spaces are replaced the same way, so any id names
    # exactly one file directly inside the artifact directory.
    let mixed = defaultArtifactPath("dir/sub\\name with space:case", root)
    check mixed.parentDir == artifactDir
    check mixed.extractFilename == "dir_sub_name_with_space_case" & ArtifactExt
    # An id with nothing to replace keeps its spelling.
    let plainId = defaultArtifactPath("plain_test-1.x", root)
    check plainId.extractFilename == "plain_test-1.x" & ArtifactExt
    # Without a root, the artifact directory is in the current directory.
    let underCwd = defaultArtifactPath("suite::case")
    check underCwd == "." / DefaultArtifactDir / ("suite__case" & ArtifactExt)

  test "writing to the default path creates the artifact directory and keeps the real test id":
    let root = freshDir("default_path")
    let a = sampleArtifact(deterministic = true)
    let path = defaultArtifactPath(a.testId, root)
    require not dirExists(root / DefaultArtifactDir)
    require writeArtifact(a, path, codec = provisionalJsonCodec()).isOk
    var names: seq[string]
    for entry in walkDir(root / DefaultArtifactDir):
      names.add entry.path.extractFilename
    check names == @["suite__sample" & ArtifactExt]
    # Only the file name is sanitized: the artifact keeps the id it was given.
    let back = readArtifact(path, codec = provisionalJsonCodec())
    require back.isOk
    check back.value.testId == SampleTestId

  test "write and read failures come back as errors and leave no file behind":
    let dir = freshDir("failures")
    let a = sampleArtifact(deterministic = true)
    # A codec that cannot encode: the write fails, the error names the codec,
    # and no file is written.
    let refusing = RootHashArtifactCodec(name: "refusing-codec",
                                         encode: refuseToEncode,
                                         decode: refuseToDecode)
    let target = dir / "nested" / "refused.artifact"
    let refused = writeArtifact(a, target, codec = refusing)
    check refused.isErr
    if refused.isErr:
      check "refusing-codec" in refused.error
    check not fileExists(target)
    # A path that is a directory cannot be written as a file.
    check writeArtifact(a, dir, codec = provisionalJsonCodec()).isErr
    # A file that is not there cannot be read, by either codec.
    for codec in [provisionalJsonCodec(), ctfsNamespaceCodec()]:
      checkpoint("codec: " & codec.name)
      check readArtifact(dir / "absent.artifact", codec = codec).isErr

  test "the default codec is whichever was installed last, and an explicit codec wins":
    let dir = freshDir("default_codec")
    let path = dir / "artifact.bin"
    let a = sampleArtifact(deterministic = false)
    try:
      setDefaultCodec(provisionalJsonCodec())
      check defaultCodec().name == provisionalJsonCodec().name
      require writeArtifact(a, path).isOk
      # The file holds a JSON document: the JSON codec reads it back, marking
      # included ...
      let viaJson = readArtifact(path, codec = provisionalJsonCodec())
      require viaJson.isOk
      check not viaJson.value.deterministic
      # ... and the CTFS codec, asked for explicitly, refuses it.
      check readArtifact(path, codec = ctfsNamespaceCodec()).isErr
      # Installing the CTFS codec again makes it the default reader.
      setDefaultCodec(ctfsNamespaceCodec())
      check defaultCodec().name == ctfsNamespaceCodec().name
      check readArtifact(path).isErr
    finally:
      # Leave the process default as importing `ctfs_codec` set it.
      setDefaultCodec(ctfsNamespaceCodec())

  # ---- Building from a real recording and re-deciding from the artifact ----

  test "buildArtifact records the deterministic flag it is given, and nothing else changes":
    # A caller that cannot vouch for a test's inputs (for example, when the
    # files it read could not be captured) builds the artifact non-deterministic
    # so that it always re-runs.
    let sourceRoot = makeSourceRoot()
    let marked = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot,
                               deterministic = false)
    require marked.isOk
    check not marked.value.deterministic
    let plain = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot)
    require plain.isOk
    check plain.value.deterministic
    # The flag is part of neither the root hash nor the executed set.
    check marked.value.rootHash == plain.value.rootHash
    let markedKeys = depKeys(marked.value.executedFunctions)
    let plainKeys = depKeys(plain.value.executedFunctions)
    check markedKeys == plainKeys

  test "re-deciding from an artifact decides from it, never as a fresh run":
    let sourceRoot = makeSourceRoot()
    let built = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot)
    require built.isOk
    # Nothing changed since the artifact was built: skip.
    let unchanged = redecideFromArtifact(built.value, threeFuncsTrace, sourceRoot)
    check unchanged.kind == idSkipUnchanged
    # The recording is gone: re-run fail-safe rather than skip. Building an
    # artifact from a missing recording is refused for the same reason.
    let missingTrace = freshDir("no_trace") / "trace"
    let noTrace = redecideFromArtifact(built.value, missingTrace, sourceRoot)
    check noTrace.kind == idRerunFailSafe
    check buildArtifact(FixtureTestId, missingTrace, sourceRoot).isErr
    # The source the executed functions came from is gone: re-run, naming them.
    removeFile(sourceRoot / relSourcePath)
    let noSource = redecideFromArtifact(built.value, threeFuncsTrace, sourceRoot)
    check noSource.kind == idRerunChanged
    if noSource.kind == idRerunChanged:
      check "used_a" in noSource.changedFuncs
      check "used_b" in noSource.changedFuncs

  test "a non-deterministic artifact re-runs whether or not its functions changed":
    let sourceRoot = makeSourceRoot()
    let built = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot,
                              deterministic = false)
    require built.isOk
    # The marking reaches the cache entry the decision is made from.
    check not toCachedTest(built.value).deterministic
    let unchanged = redecideFromArtifact(built.value, threeFuncsTrace, sourceRoot)
    check unchanged.kind == idRerunNonDeterministic
    # The decision follows the artifact's own flag: marking an artifact that
    # was built deterministic is enough.
    let plain = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot)
    require plain.isOk
    var flipped = plain.value
    flipped.deterministic = false
    let flippedDecision = redecideFromArtifact(flipped, threeFuncsTrace, sourceRoot)
    check flippedDecision.kind == idRerunNonDeterministic
    # An edited executed function does not turn it into an ordinary re-run.
    editFunctionBody(sourceRoot, "used_a", "42 + 1")
    let edited = redecideFromArtifact(built.value, threeFuncsTrace, sourceRoot)
    check edited.kind == idRerunNonDeterministic

  test "both codecs carry the artifact through a file to the same decision":
    for codec in [provisionalJsonCodec(), ctfsNamespaceCodec()]:
      for deterministic in [true, false]:
        checkpoint(codec.name & ", deterministic = " & $deterministic)
        let sourceRoot = makeSourceRoot()
        let built = buildArtifact(FixtureTestId, threeFuncsTrace, sourceRoot,
                                  deterministic = deterministic)
        require built.isOk
        let path = defaultArtifactPath(FixtureTestId, sourceRoot)
        require writeArtifact(built.value, path, codec = codec).isOk
        # A later run has only the file.
        let loaded = readArtifact(path, codec = codec)
        require loaded.isOk
        check loaded.value.deterministic == deterministic
        check loaded.value.rootHash == built.value.rootHash
        let loadedKeys = depKeys(loaded.value.executedFunctions)
        let builtKeys = depKeys(built.value.executedFunctions)
        check loadedKeys == builtKeys
        let expected = if deterministic: idSkipUnchanged else: idRerunNonDeterministic
        let d = redecideFromArtifact(loaded.value, threeFuncsTrace, sourceRoot)
        check d.kind == expected

# Remove the directories this run created. Failing to clean up is not a test
# failure.
try:
  removeDir(scratchBase)
except CatchableError:
  discard
