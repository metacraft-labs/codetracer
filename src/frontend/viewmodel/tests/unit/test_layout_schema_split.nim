## test_layout_schema_split.nim — the docking core versions its tree SHAPE;
## CodeTracer versions its pane VOCABULARY and migrates it before the core
## decodes. Each half is exercised on its own.
##
## * A document that needs only a VOCABULARY step (a v5 layout placing the
##   retired Timeline pane) loads with the core's shape migrations skipped —
##   decoded as if already at the current shape — once CodeTracer's
##   vocabulary migrations have run; without them it is refused, naming the
##   pane.
## * A document that needs only a SHAPE step (a v1 layout, which has no
##   `docked` list) loads with CodeTracer's vocabulary migrations skipped;
##   decoded at the current shape it is refused for the missing list.
## * The core's sources name no CodeTracer pane spelling: the vocabulary is
##   CodeTracer's alone.
##
## Nothing is stood in for: the documents are literal saved layouts, and the
## source scan reads the checkout's own files.

import std/[json, os, strutils, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 13

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  coreSources = currentSourcePath().parentDir() / ".." / ".." / ".." / ".." /
                ".." / "libs" / "ct-docking-layout" / "src" / "ct_docking_layout"
  CoreModules = ["layout_model", "layout_interaction", "golden_layout_hit",
                 "extent_distribution", "auto_hide_hover", "window_set",
                 "arrangement_relation"]

  v5Timeline = """{"version": 5, "layout": {"kind": "row", "children": [
      {"kind": "pane", "pane": "editor"},
      {"kind": "stack", "activeIndex": 1, "children": [
        {"kind": "pane", "pane": "state"},
        {"kind": "pane", "pane": "timeline"}]}]},
      "docked": [{"pane": "timeline", "edge": "bottom", "order": 0}]}"""
  v1Bare = """{"version": 1, "layout": {"kind": "row", "children": [
      {"kind": "pane", "pane": "editor", "weight": 3.0},
      {"kind": "pane", "pane": "calltrace"}]}}"""

proc decodeError(body: proc ()): LayoutDecodeErrorKind =
  ## The kind a decode raised, or `ldeNotAnObject` as "nothing raised"'s
  ## stand-in is never confused with a real refusal: every caller below
  ## expects a different kind.
  try:
    body()
  except LayoutDecodeError as e:
    return e.kind
  ldeNotAnObject

suite "CodeTracer's vocabulary migrations, on their own":

  test "a v5 Timeline layout loads with the core's shape steps skipped":
    let doc = parseJson(v5Timeline)
    let full = restoreLayoutDocument(doc)
    let vocabularyOnly = restoreLayoutShape(migrateVocabulary(doc, 5),
                                            CodeTracerPanes, LayoutShapeVersion)
    ck equalTrees(full.tree, vocabularyOnly.tree)
    ck full.docked == vocabularyOnly.docked
    ck not full.tree.contains(paneId("timeline")) and full.docked.len == 0

  test "without them, the retired pane is refused by name":
    let doc = parseJson(v5Timeline)
    ck decodeError(proc () =
      discard restoreLayoutShape(doc, CodeTracerPanes, shapeOfVersion(5))) ==
        ldeUnknownPane

  test "a vocabulary step runs only for documents older than it":
    let doc = parseJson(v5Timeline)
    ck $migrateVocabulary(doc, 6) == $doc
    ck $migrateVocabulary(doc, 5) != $doc

suite "the docking core's shape migrations, on their own":

  test "a v1 layout loads with CodeTracer's vocabulary steps skipped":
    let doc = parseJson(v1Bare)
    let full = restoreLayoutDocument(doc)
    let shapeOnly = restoreLayoutShape(doc, CodeTracerPanes, shapeOfVersion(1))
    ck equalTrees(full.tree, shapeOnly.tree)
    ck shapeOnly.docked.len == 0

  test "decoded as the current shape, it is refused for the missing list":
    let doc = parseJson(v1Bare)
    ck decodeError(proc () =
      discard restoreLayoutShape(doc, CodeTracerPanes, LayoutShapeVersion)) ==
        ldeMissingField

  test "every CodeTracer version maps onto a shape the core reads":
    var ok = true
    for v in FirstLayoutSchemaVersion .. LayoutSchemaVersion:
      let s = shapeOfVersion(v)
      ok = ok and s >= FirstLayoutShapeVersion and s <= LayoutShapeVersion
    ck ok
    ck shapeOfVersion(LayoutSchemaVersion) == LayoutShapeVersion

suite "the docking core names no CodeTracer pane":

  test "no core module spells a CodeTracer pane as a string":
    var found: seq[string] = @[]
    for m in CoreModules:
      let text = readFile(coreSources / (m & ".nim"))
      for k in PaneKind:
        if text.contains("\"" & $k & "\""):
          found.add m & ": \"" & $k & "\""
      for retired in RetiredPaneSpellings:
        if text.contains("\"" & retired & "\""):
          found.add m & ": \"" & retired & "\""
    checkpoint found.join("; ")
    ck found.len == 0

  test "no core module names CodeTracer's pane type":
    var found: seq[string] = @[]
    for m in CoreModules:
      for line in readFile(coreSources / (m & ".nim")).splitLines:
        if "PaneKind" in line:
          found.add m & ": " & line.strip
    checkpoint found.join("; ")
    ck found.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
