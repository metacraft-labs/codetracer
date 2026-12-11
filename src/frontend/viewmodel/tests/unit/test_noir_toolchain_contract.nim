## test_noir_toolchain_contract.nim
##
## The Noir toolchain decoder's promises at their edges, pinned one at a time:
## the parts of `noir_build.nim` that the larger suites
## (`test_noir_build_marshalling`, `test_noir_test_run`) only reach with the
## values the real wasm module happens to answer.
##
##   - A diagnostic or a test outcome that is not a JSON object decodes to an
##     empty row (unknown severity, unknown verdict) instead of raising.
##     `parseNoirDiagnostic` probes every field so that a change in the wire
##     shape degrades a row rather than failing a build, and a node that is no
##     longer an object at all is the far end of such a change.
##   - A refusal on the FIRST line of a manifest is positioned on a line.
##     Positions are 1-based, so line 1 is a real jump target; only 0 (or no
##     line at all) means "a file and no line".
##   - A failure's sentence and a `should_fail` row's note drop a part only
##     when it is empty, never because it is short: a one-character runner
##     verdict and a one-character `should_fail_with` substring are still
##     shown.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node). Every subject is a
## pure decoder, so every assertion is backend-independent.
##
## Compile and run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_noir_toolchain_contract.nim
##   nim js -d:nodejs -r src/frontend/viewmodel/tests/unit/test_noir_toolchain_contract.nim

import std/[json, unittest]

import ../../platform/noir_build

const ShortVerdicts =
  """{"ok":true,"passed":0,"failed":2,"skipped":0,"tests":[""" &
  """{"name":"tests::one_is_two","status":"fail","message":"F","should_fail":false,""" &
  """"has_arguments":false,"file":"app/src/main.nr","line":10,"column":1,""" &
  """"diagnostic":{"message":"Assertion failed: one is not two","file":"app/src/main.nr",""" &
  """"line":11,"column":12,"severity":"error"}},""" &
  """{"name":"tests::bare","status":"fail","message":"F","should_fail":false,""" &
  """"has_arguments":false,"file":"app/src/main.nr","line":20,"column":1}]}"""
  ## A `TestVfsResponse` with two failing tests whose runner verdict is a
  ## single character: one with the user's assertion text beside it in
  ## `diagnostic`, one with nothing else to say.

suite "a row that is not a JSON object degrades instead of raising":
  test "a diagnostic that is not an object decodes to an empty row of unknown severity":
    # A bare string, an array, a number, a JSON `null` and no node at all:
    # each is what a diagnostic looks like after its schema changed under us.
    # The decoder is documented to degrade "rather than raising inside a
    # build", so every one of them is a row with nothing in it.
    for node in [%"Assertion failed: one is not two",
                 %*["hello_noir/src/main.nr", 3], %3, newJNull(),
                 JsonNode(nil)]:
      let diagnostic = parseNoirDiagnostic(node)
      check diagnostic.message == ""
      check diagnostic.file == ""
      check diagnostic.line == 0
      check diagnostic.column == 0
      check diagnostic.endLine == 0
      check diagnostic.endColumn == 0
      check diagnostic.startByte == 0
      check diagnostic.endByte == 0
      check diagnostic.secondaryMessages.len == 0
      check diagnostic.notes.len == 0
      # There was no severity to read. That is `ndsUnknown` with an empty
      # raw word, and NOT `ndsError`: an absent severity must not be painted
      # as an error the user has to fix.
      check diagnostic.severity == ndsUnknown
      check diagnostic.severityText == ""

    # Control: the same decoder still reads a diagnostic that IS an object,
    # so the empty rows above are about their input and not about a decoder
    # that answers empty for everything.
    let real = parseNoirDiagnostic(%*{
      "message": "Assertion failed: one is not two",
      "file": "hello_noir/src/main.nr", "line": 3, "severity": "error"})
    check real.message == "Assertion failed: one is not two"
    check real.file == "hello_noir/src/main.nr"
    check real.line == 3
    check real.severity == ndsError

  test "a test outcome that is not an object is an unknown verdict, not a failure":
    # An unrecognised outcome is a statement about the tooling. Reporting it
    # as a failing test would tell the user their program is broken.
    let outcome = parseNoirTestOutcome(%"tests::one_is_two")
    check outcome.name == ""
    check outcome.status == ntsUnknown
    check outcome.statusText == ""
    check not noirTestFailed(outcome.status)
    check outcome.message == ""
    check not outcome.shouldFail
    check outcome.expectedFailure == ""
    check not outcome.hasDiagnostic
    check outcome.line == 0

suite "a refusal on the first line of a manifest":
  test "line 1 is a line to jump to, not merely a file":
    # Positions are 1-based (`NoirDiagnostic.line` reserves `0` for "no
    # position"), so a refusal at line 1 names the first line of
    # `Nargo.toml`: a real place to jump to, and the boundary of the rule.
    let response = parseNoirCompileResponse(
      """{"ok":false,"stage":"resolve","kind":"git-dependency-refused",""" &
      """"message":"hello_noir/Nargo.toml:1:1: the dependency `util` is a GIT dependency",""" &
      """"manifest":"hello_noir/Nargo.toml","line":1,"column":1}""")
    check response.decoded
    check not response.ok
    check response.manifest == "hello_noir/Nargo.toml"
    check response.line == 1
    check response.column == 1
    check hasRefusalPosition(response)
    check refusalIsPositioned(response)

    # Control: the same refusal with no line names the file and no line, so
    # the answer above is decided by the line and not by the manifest alone.
    let fileOnly = parseNoirCompileResponse(
      """{"ok":false,"stage":"resolve","kind":"missing-manifest",""" &
      """"message":"hello_noir/Nargo.toml: no Nargo.toml at this path",""" &
      """"manifest":"hello_noir/Nargo.toml"}""")
    check hasRefusalPosition(fileOnly)
    check not refusalIsPositioned(fileOnly)

suite "a failure is described by every part that is not empty":
  test "a one-character runner verdict is kept beside the user's assertion text":
    let response = parseNoirTestResponse(ShortVerdicts)
    check response.decoded
    check response.tests.len == 2
    let withDetail = response.tests[0]
    check withDetail.message == "F"
    check withDetail.hasDiagnostic
    # Both halves, in order: the runner's verdict, then what the user wrote.
    check noirTestFailureText(withDetail) == "F — Assertion failed: one is not two"

  test "a one-character runner verdict with nothing beside it is the whole sentence":
    let response = parseNoirTestResponse(ShortVerdicts)
    check response.tests.len == 2
    let bare = response.tests[1]
    check bare.status == ntsFail
    check not bare.hasDiagnostic
    # A failing row with an empty sentence is a red row nobody can act on.
    check noirTestFailureText(bare) == "F"

  test "a one-character should_fail_with substring is named in the expectation note":
    let response = parseNoirTestResponse(
      """{"ok":true,"passed":2,"failed":0,"skipped":0,"tests":[""" &
      """{"name":"tests::rejects_zero","status":"pass","should_fail":true,""" &
      """"expected_failure":"0","has_arguments":false},""" &
      """{"name":"tests::rejects_anything","status":"pass","should_fail":true,""" &
      """"has_arguments":false}]}""")
    check response.tests.len == 2
    # `#[test(should_fail_with = "0")]` asks for a particular failure, and the
    # note must say which, however short the required substring is.
    check response.tests[0].expectedFailure == "0"
    check noirTestExpectationNote(response.tests[0]) == "expected to fail with `0`"
    # Control: a bare `#[test(should_fail)]` accepts any failure and says so.
    check response.tests[1].expectedFailure == ""
    check noirTestExpectationNote(response.tests[1]) == "expected to fail"
