## test_layout_corpus_roundtrip.nim — every saved layout CodeTracer has
## decodes to the same tree and re-encodes to the same bytes, before and
## after a change to the docking-layout core.
##
## The corpus is every layout document and tree the repository carries or
## builds: the saved documents under `src/tests/visual/`, the generated
## shared default (`shared_default_layout.generated.json`), the defaults the
## code authors (`defaultReplayLayout`, the shared default and edit layouts
## with their docked panes, every fold depth of each), and hand-written
## documents for the encodings no file carries (a docked extension pane and an
## extension neighbour, schema versions 11 and 12). Each entry is decoded
## with CodeTracer's codec and encoded again; the encoding is compared with
## `layout_corpus.golden.json` beside this file.
##
## THE GOLDEN IS RECORDED BY THIS SAME SUITE on the tree BEFORE a change
## (`LAYOUT_CORPUS_RECORD=1`), which is why the suite uses only API that
## exists on both sides of the docking core's move to opaque pane ids:
## the encoding writes every field `equalTrees` compares, so an equal encoding
## is the same tree. A golden recorded on the changed tree would prove
## nothing; record it on the base and say which commit in the change that
## adds or moves it.
##
## Nothing is stood in for: the files are read from the checkout and every
## value is produced by the product's own code.

import std/[json, os, strutils, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 22

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  here = currentSourcePath().parentDir()
  repoRoot = here / ".." / ".." / ".." / ".." / ".."
  goldenPath = here / "layout_corpus.golden.json"

  dockedExtensionV11 = """{"version": 11,
    "layout": {"kind": "row", "children": [
      {"kind": "pane", "pane": "editor", "weight": 2.0},
      {"kind": "pane", "contributedPane": "acme-tools.flame/graph"}]},
    "docked": [
      {"contributedPane": "acme-tools.flame/notes", "edge": "left", "order": 0,
       "title": "Notes", "besideContributedPane": "acme-tools.flame/graph",
       "besideBefore": true, "weight": 1.5},
      {"pane": "calltrace", "edge": "bottom", "order": 0, "beside": "editor"}]}"""
  dockShareV12 = """{"version": 12,
    "layout": {"kind": "column", "children": [
      {"kind": "stack", "activeIndex": 1, "children": [
        {"kind": "pane", "pane": "state", "title": "Variables"},
        {"kind": "pane", "pane": "eventLog"}]},
      {"kind": "pane", "pane": "editor"}]},
    "docked": [{"pane": "buildOutput", "edge": "bottom", "order": 0,
                "title": "BUILD", "openShare": 40}]}"""

proc corpus(): seq[(string, JsonNode)] =
  ## Every entry, as `(name, canonical encoding)`.
  for name in ["plat40-layout.json", "plat41-all-panes.json",
               "plat41-layout.json"]:
    let doc = parseFile(repoRoot / "src" / "tests" / "visual" / name)
    result.add ("visual/" & name, saveLayout(restoreLayoutDocument(doc)))
  let generated = parseFile(repoRoot / "src" / "frontend" / "headless_app" /
                            "shared_default_layout.generated.json")
  result.add ("shared_default_layout.generated.json",
              toJson(fromJson(generated)))
  result.add ("defaultReplayLayoutValue",
              saveLayout(defaultReplayLayoutValue()))
  result.add ("sharedBundledLayout", toJson(sharedBundledLayout()))
  for (name, shared) in [("sharedDefaultLayout", sharedDefaultLayout()),
                         ("sharedEditLayout", sharedEditLayout())]:
    result.add (name, saveLayout(initLayout(shared.tree, shared.docked)))
    for depth in 0 .. maxFoldDepth(shared):
      result.add (name & "/fold" & $depth,
                  toJson(foldLayout(shared, depth)))
  for (name, text) in [("docked-extension-v11", dockedExtensionV11),
                       ("dock-share-v12", dockShareV12)]:
    result.add (name, saveLayout(restoreLayoutDocument(parseJson(text))))

proc withoutVersion(j: JsonNode): JsonNode =
  ## The encoding with its `version` key removed: a version bump that changes
  ## nothing else (a new optional key, written only when set) moves that
  ## number and must not move any other byte. The version itself is checked
  ## against `LayoutSchemaVersion` below.
  result = copy(j)
  if result.kind == JObject and result.hasKey("version"):
    result.delete("version")

suite "every saved layout round-trips to the same tree and bytes":

  test "the corpus matches the golden recorded before the change":
    let entries = corpus()
    if getEnv("LAYOUT_CORPUS_RECORD") == "1":
      var golden = newJObject()
      for (name, encoded) in entries:
        golden[name] = encoded
      writeFile(goldenPath, golden.pretty & "\n")
      echo "RECORDED ", entries.len, " entries to ", goldenPath
      countedAssertions = ExpectedAssertions
      return
    let golden = parseFile(goldenPath)
    ck golden.len == entries.len
    for (name, encoded) in entries:
      checkpoint name
      ck golden.hasKey(name) and $withoutVersion(golden[name]) ==
        $withoutVersion(encoded)
    var current = 0
    for (name, encoded) in entries:
      if not encoded.hasKey("version") or
          encoded["version"].getInt == LayoutSchemaVersion:
        inc current
    ck current == entries.len

  test "re-encoding a decoded entry is the identity":
    # The second half of the law, needing no golden: what the codec writes,
    # it reads back to the same bytes.
    var stable = 0
    for (name, encoded) in corpus():
      let again =
        if encoded.hasKey("version"): saveLayout(restoreLayoutDocument(encoded))
        else: toJson(fromJson(encoded))
      if $again == $encoded: inc stable
      else: checkpoint name & " does not re-encode to itself"
    ck stable == corpus().len

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
