## Cross-language round-trip: Nim reads back the Rust-written `.cowbt` fixture.
##
## `CowNamespaceWriter` (Rust, `src/db-backend/`) wrote
## `src/db-backend/tests/fixtures/cow_namespace/cow_btree_rust_typea.cowbt`
## with 300 Type-A (`cltTypeA`) entries.  The companion `.manifest` lists every
## `(key, descriptor-hex)` pair.  This test loads the fixture with the Nim
## `loadCowBTree` reader and verifies every entry — closing the cross-read loop
## that `src/db-backend/tests/cow_namespace_crossread_test.rs` left as
## `NOT CLOSED` (lines 176-184 of that file).
##
## The fixture path is resolved relative to `currentSourcePath` so the test
## finds it regardless of working directory, git-worktree depth or CI layout.

import std/[os, algorithm, unittest, strutils, sequtils]

import codetracer_ctfs/cow_btree

const
  fixtureDir = currentSourcePath().parentDir.parentDir.parentDir /
               "db-backend" / "tests" / "fixtures" / "cow_namespace"
  cowbtFile    = fixtureDir / "cow_btree_rust_typea.cowbt"
  manifestFile = fixtureDir / "cow_btree_rust_typea.manifest"

proc parseManifest(path: string): seq[(uint64, seq[byte])] =
  ## Parse `<decimal-key> <hex-bytes>` lines into (key, descriptor) pairs.
  for line in readFile(path).strip.splitLines:
    let parts = line.split(' ')
    doAssert parts.len == 2, "malformed manifest line: " & line
    let key  = parseBiggestUInt(parts[0]).uint64
    let hexs = parts[1]
    doAssert hexs.len mod 2 == 0, "odd hex length in manifest: " & hexs
    var desc = newSeq[byte](hexs.len div 2)
    for i in 0 ..< desc.len:
      desc[i] = byte(parseHexInt(hexs[i * 2 .. i * 2 + 1]))
    result.add((key, desc))

suite "cow_btree cross-read: Nim reads Rust-written cltTypeA fixture":

  test "loads the fixture without error":
    let raw = cast[seq[byte]](readFile(cowbtFile))
    let loaded = loadCowBTree(raw, cltTypeA)
    check loaded.isOk

  test "every manifest entry matches the lookup result":
    let raw    = cast[seq[byte]](readFile(cowbtFile))
    let loaded = loadCowBTree(raw, cltTypeA)
    require loaded.isOk
    let tree   = loaded.value
    let pairs  = parseManifest(manifestFile)
    check pairs.len == 300
    for (key, expected) in pairs:
      let got = tree.lookup(key)
      check(got.isOk)
      if not got.isOk: continue
      check got.value == expected

  test "key set matches manifest exactly":
    let raw    = cast[seq[byte]](readFile(cowbtFile))
    let loaded = loadCowBTree(raw, cltTypeA)
    require loaded.isOk
    let tree   = loaded.value
    let pairs  = parseManifest(manifestFile)
    let keys   = tree.keys()
    require keys.isOk
    let treeKeys = keys.value.sorted
    let maniKeys = pairs.mapIt(it[0]).sorted
    check treeKeys == maniKeys
