## Helpers shared by the suites that drive ``ct test`` over Nim test sources
## collected through the tests entry (``frameworks/nim_tests_entry.nim``):
## discovery through the default registry, ``ct test run`` over a partition of
## item ids with the run's own summary and events read back, and the checks a
## suite makes on the ``nim`` it builds with.
##
## Not a test itself (its name does not end in ``_test``); imported by
## ``cs_m14_ct_test_collects_through_entry_test.nim`` and
## ``ct_test_collects_own_unittest_test.nim``.

import std/[json, os, sequtils, strutils]

import ct_test
import contracts
import discovery
import process_exec

proc discoverFile*(root, file: string): DiscoverResponse =
  ## ``ct test discover --file <root>/<file>``, through the default registry.
  discover(DiscoverRequest(scope: dskFile, workspaceRoot: root,
    file: root / file, jsonOutput: true), newDefaultProviderRegistry(),
    newDiscoveryCache())

proc discoverWorkspace*(root: string): DiscoverResponse =
  ## ``ct test discover`` over the whole of ``root``.
  discover(DiscoverRequest(scope: dskWorkspace, workspaceRoot: root,
    jsonOutput: true), newDefaultProviderRegistry(), newDiscoveryCache())

proc nimItems*(response: DiscoverResponse): seq[TestItem] =
  ## Every item the Nim provider reported.
  for catalog in response.catalogs:
    if catalog.provider.id == "nim-unittest":
      result.add catalog.items

proc itemsOf*(response: DiscoverResponse; file: string): seq[TestItem] =
  ## The Nim provider's items for ``file`` (relative to the workspace root).
  response.nimItems.filterIt(it.file == file)

proc messages*(response: DiscoverResponse): string =
  ## Every diagnostic message of the response and its catalogs, one per line.
  for d in response.diagnostics:
    result.add d.message & "\n"
  for catalog in response.catalogs:
    for d in catalog.diagnostics:
      result.add d.message & "\n"

proc idOf*(items: seq[TestItem]; selector: string): string =
  ## The id of the item whose selector is ``selector``.
  for item in items:
    if item.selector == selector:
      return item.id
  raise newException(ValueError, "no item with selector " & selector)

type RunResult* = object
  ## What one ``ct test run`` reported.
  code*: int
  summary*: JsonNode
  finished*: seq[JsonNode]   ## the `test-finished` events
  output*: string            ## every `output` event's text, concatenated

proc runIds*(root: string; ids: seq[string]; name: string; file = "";
    scratchRoot = ""): RunResult =
  ## ``ct test run`` over ``root``, admitting only ``ids``; with ``file``,
  ## ``--file <file>`` limits the run's discovery to that one source. The
  ## partition, summary and events live in ``<scratchRoot>/.run-<name>``
  ## (``scratchRoot`` defaults to ``root``).
  let scratch = (if scratchRoot.len > 0: scratchRoot else: root) /
    ".run-" & name
  createDir(scratch)
  writeFile(scratch / "partition.txt", ids.join("\n") & "\n")
  var args = @["test", "run", "--workspace", root,
    "--partition", "file:" & scratch / "partition.txt",
    "--threads", "2", "--no-certificate",
    "--summary", scratch / "summary.json",
    "--events", scratch / "events.jsonl"]
  if file.len > 0:
    args.add ["--file", file]
  result.code = runCtTest(args, newDefaultProviderRegistry(),
    newDiscoveryCache())
  result.summary = parseJson(readFile(scratch / "summary.json"))
  for line in readFile(scratch / "events.jsonl").splitLines:
    if line.strip.len == 0:
      continue
    let event = parseJson(line)
    case event["kind"].getStr
    of "test-finished": result.finished.add event
    of "output": result.output.add event["output"].getStr
    else: discard

proc requireForkUnittest*() =
  ## Refuse, with the remedy, a ``nim`` on ``PATH`` whose ``std/unittest``
  ## does not answer the tests entry: the codetracer Nim fork from 4fda9ccd
  ## on, whose ``lib/pure/unittest.nim`` documents ``--run-exact``. The
  ## library directory is read from ``nim dump``, which prints the search
  ## path (the library's ``pure`` directory among it) on its output.
  let nim = findExe("nim")
  if nim.len == 0:
    raise newException(IOError, "this suite needs `nim` on PATH (the dev " &
      "shell's codetracer Nim fork)")
  let dump = execCaptured(@[nim, "dump", "--hints:off"])
  var unittestFile = ""
  for line in dump.output.splitLines:
    let dir = line.strip
    if dir.endsWith("pure") and fileExists(dir / "unittest.nim"):
      unittestFile = dir / "unittest.nim"
      break
  if unittestFile.len == 0:
    raise newException(IOError, "could not find the std/unittest of " & nim &
      " in `nim dump`:\n" & dump.output)
  if "--run-exact" notin readFile(unittestFile):
    raise newException(IOError, unittestFile & " does not answer the tests " &
      "entry (it has no --run-exact); this suite needs the codetracer Nim " &
      "fork from 4fda9ccd on, which the dev shell's reprobuild pin supplies")
