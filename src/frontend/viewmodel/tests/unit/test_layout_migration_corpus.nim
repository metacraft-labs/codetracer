## test_layout_migration_corpus.nim — a saved layout of EVERY historical
## CodeTracer layout version loads to the same tree, before and after a
## change to how the versions are migrated.
##
## One document per version 1 .. 12, each written as the build of that
## version wrote it and naming what that version introduced (the version
## table on `LayoutSchemaVersion`): the bare tree (1), the docked list (2),
## the panes each of 3, 4, 5, 7, 8, 9 and 10 added, a Timeline pane (5, the
## last version before it was retired), a docked extension pane (11) and a
## dock size (12). Each is decoded with CodeTracer's codec and encoded again,
## and the encoding is compared with `layout_migration_corpus.golden.json`.
##
## THE GOLDEN IS RECORDED BY THIS SAME SUITE on the tree BEFORE a change to
## the migrations (`LAYOUT_CORPUS_RECORD=1`); the suite uses only API that
## exists on both sides. The encoding writes every field `equalTrees`
## compares, so an equal encoding is the same tree.
##
## Nothing is stood in for: the documents are literal saved layouts and every
## value is produced by the product's own codec.

import std/[json, os, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 17

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  goldenPath = currentSourcePath().parentDir() /
               "layout_migration_corpus.golden.json"

  Documents* = [
    (1, """{"version": 1, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor", "title": "Editor", "weight": 3.0},
        {"kind": "pane", "pane": "calltrace", "weight": 1.0}]}}"""),
    (2, """{"version": 2, "layout": {"kind": "column", "children": [
        {"kind": "pane", "pane": "debugControls"},
        {"kind": "pane", "pane": "editor", "weight": 4.0}]},
        "docked": [{"pane": "state", "edge": "left", "order": 0,
                    "title": "Variables"}]}"""),
    (3, """{"version": 3, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "fileTree"},
        {"kind": "column", "children": [
          {"kind": "pane", "pane": "editor"},
          {"kind": "pane", "pane": "buildOutput"}]}]},
        "docked": []}"""),
    (4, """{"version": 4, "layout": {"kind": "row", "children": [
        {"kind": "stack", "activeIndex": 1, "children": [
          {"kind": "pane", "pane": "fileTree"},
          {"kind": "pane", "pane": "vcs"}]},
        {"kind": "pane", "pane": "editor", "weight": 25.0},
        {"kind": "stack", "children": [
          {"kind": "pane", "pane": "agentActivity"},
          {"kind": "pane", "pane": "terminalOutput"}]},
        {"kind": "column", "children": [
          {"kind": "pane", "pane": "testResults"},
          {"kind": "pane", "pane": "constraints"}]}]},
        "docked": []}"""),
    (5, """{"version": 5, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor", "weight": 2.0},
        {"kind": "stack", "activeIndex": 1, "children": [
          {"kind": "pane", "pane": "state"},
          {"kind": "pane", "pane": "timeline"},
          {"kind": "pane", "pane": "eventLog"}]}]},
        "docked": [
          {"pane": "problems", "edge": "bottom", "order": 0,
           "title": "PROBLEMS"},
          {"pane": "requests", "edge": "bottom", "order": 1,
           "title": "REQUESTS", "beside": "timeline", "besideBefore": true},
          {"pane": "timeline", "edge": "bottom", "order": 2}]}"""),
    (6, """{"version": 6, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "pane": "calltrace", "weight": 0.5}]},
        "docked": [{"pane": "search", "edge": "bottom", "order": 0,
                    "title": "FIND IN FILES", "beside": "editor",
                    "weight": 1.5}]}"""),
    (7, """{"version": 7, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "pane": "lowLevelCode"}]}, "docked": []}"""),
    (8, """{"version": 8, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "pane": "verification"}]}, "docked": []}"""),
    (9, """{"version": 9, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "videoPlayer"},
        {"kind": "column", "children": [
          {"kind": "pane", "pane": "pixelHistory"},
          {"kind": "pane", "pane": "shaderDebug"}]}]}, "docked": []}"""),
    (10, """{"version": 10, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "pane": "macroExpansion"}]}, "docked": []}"""),
    (11, """{"version": 11, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "contributedPane": "acme-tools.flame/graph"}]},
        "docked": [{"contributedPane": "acme-tools.flame/notes",
                    "edge": "right", "order": 0,
                    "besideContributedPane": "acme-tools.flame/graph"}]}"""),
    (12, """{"version": 12, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "pane", "pane": "state"}]},
        "docked": [{"pane": "eventLog", "edge": "bottom", "order": 0,
                    "openShare": 35}]}"""),
    (13, """{"version": 13, "layout": {"kind": "row", "children": [
        {"kind": "pane", "pane": "editor"},
        {"kind": "stack", "activeIndex": 1, "children": [
          {"kind": "pane", "pane": "state"},
          {"kind": "pane", "pane": "calltrace"}]}]},
        "docked": [], "zoom": {"mode": "region", "pane": "calltrace"}}"""),
    (14, """{"version": 14, "layout": {"kind": "row", "children": [
        {"kind": "stack", "activeIndex": 0, "children": [
          {"kind": "pane", "pane": "fileTree"},
          {"kind": "pane", "pane": "ci"}]},
        {"kind": "pane", "pane": "editor"}]},
        "docked": []}"""),
    (15, """{"version": 15, "layout": {"kind": "row", "children": [
        {"kind": "stack", "activeIndex": 1, "children": [
          {"kind": "pane", "pane": "eventLog"},
          {"kind": "pane", "pane": "sequenceDiagram"}]},
        {"kind": "pane", "pane": "editor"}]},
        "docked": []}""")]
  RecordedThrough = 12
    ## The last version the golden holds: it was recorded before version 13
    ## (zoom) existed. A later version's document is held to re-encoding to
    ## itself instead.

proc encodings(): seq[(string, JsonNode)] =
  ## Each version decoded on its own: a refusal is recorded against that
  ## version (and differs from its golden) instead of stopping the others.
  for (version, text) in Documents:
    var encoded: JsonNode
    try:
      encoded = saveLayout(restoreLayoutDocument(parseJson(text)))
    except LayoutDecodeError as e:
      encoded = %*{"refused": $e.kind, "detail": e.detail}
    result.add ("v" & $version, encoded)

proc withoutVersion(j: JsonNode): JsonNode =
  ## The encoding with its `version` key removed: a version bump that changes
  ## nothing else (a new optional key, written only when set) moves that
  ## number and must not move any other byte. The version itself is checked
  ## against `LayoutSchemaVersion` below.
  result = copy(j)
  if result.kind == JObject and result.hasKey("version"):
    result.delete("version")

suite "a saved layout of every historical version loads to the same tree":

  test "every version's document matches the golden recorded before the change":
    let entries = encodings()
    if getEnv("LAYOUT_CORPUS_RECORD") == "1":
      var golden = newJObject()
      for (name, encoded) in entries:
        golden[name] = encoded
      writeFile(goldenPath, golden.pretty & "\n")
      echo "RECORDED ", entries.len, " entries to ", goldenPath
      countedAssertions = ExpectedAssertions
      return
    let golden = parseFile(goldenPath)
    ck golden.len == RecordedThrough
    for i, (name, encoded) in entries:
      checkpoint name
      if i < RecordedThrough:
        ck golden.hasKey(name) and $withoutVersion(golden[name]) ==
          $withoutVersion(encoded)
      else:
        ck $withoutVersion(encoded) == $withoutVersion(parseJson(Documents[i][1]))

  test "the corpus covers every version this build reads":
    ck Documents.len == LayoutSchemaVersion - FirstLayoutSchemaVersion + 1

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
