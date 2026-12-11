## Behaviour tests for the view vocabulary's checks and registers: the
## portability scan (`checkPortable`, `describeViolation`, `describeReport`),
## the admission test (`mediumWordsIn`, `describeAdmission`, `Rejections`)
## and the front-end mapping table (`absentEntries`, `mappingSummary`).
##
## Written against a mutation pass over `view_vocabulary/portability.nim`,
## `admission.nim` and `mappings.nim` (one small change at a time to their
## source, the existing suites run, the survivors read). Every case below
## fails on at least one change that kept the rest of the tree green, and
## asserts what the modules' documentation states: which bytes and which tags
## are medium markup and which are ordinary text, that every text a node
## carries is scanned, that a native view is reported once and not read, that
## medium words are matched as whole words, and how each report is worded.

import std/[strutils, unittest]
import assertion_tally

import view_vocabulary

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 174
  ## Written from a run; the whole-run check at the end of the file compares.

func opt(id, label: string): ViewOption =
  ViewOption(id: id, label: label)

func spelled(s: MappingStatus): string =
  ## A mapping status as the summary spells it.
  case s
  of msComplete: "complete"
  of msPartial: "partial"
  of msAbsent: "ABSENT"

func kindsOf(r: PortabilityReport): seq[ViolationKind] =
  for v in r.violations: result.add v.kind

template markupOnly(n: ViewNode) =
  ## The node's text is refused as medium markup, and for nothing else.
  ck kindsOf(checkPortable(n)) == @[pvMediumMarkup]

template portable(n: ViewNode) =
  ck checkPortable(n).violations.len == 0
  ck isPortable(n)

# ---------------------------------------------------------------------------
# Portability
# ---------------------------------------------------------------------------

suite "portability: terminal control bytes":

  test "ESC and every C0 control are medium markup":
    markupOnly viewText("t", "\e[31mred")
    markupOnly viewText("t", "a\x00b")
    markupOnly viewText("t", "a\x07b")
    markupOnly viewText("t", "a\x1fb")

  test "tab and newline are ordinary text":
    portable viewText("t", "a\tb")
    portable viewText("t", "line one\nline two")
    portable viewText("t", " ~ printable ASCII ~ ")

suite "portability: HTML markup":

  test "a listed tag is markup, opened, with attributes, closed or self-closed":
    markupOnly viewText("t", "<div>x")
    markupOnly viewText("t", "<span class=\"warn\">x")
    markupOnly viewText("t", "line<br/>break")
    markupOnly viewText("t", "x</p>")
    markupOnly viewText("t", "x</td >")

  test "a tag is markup in any letter case":
    markupOnly viewText("t", "<DIV>x</DIV>")
    markupOnly viewText("t", "<Br/>")

  test "angle brackets that are not a listed tag are ordinary text":
    portable viewText("t", "a < b and c > d")
    portable viewText("t", "Vec<T>")
    portable viewText("t", "HashMap<String, i32>")
    portable viewText("t", "<unknown>")

  test "a Markdown source may hold HTML, but not control bytes":
    portable viewMarkdown("m", "a <br> b")
    markupOnly viewMarkdown("m", "a \e[0m b")

suite "portability: every text a node carries is scanned":

  test "a label":
    markupOnly viewButton("b", "<b>Run</b>")

  test "an Image's alt":
    markupOnly viewImage("i", "image/png", "<i>chart</i>")

  test "an option's label":
    markupOnly viewSelect("s", @[opt("a", "<em>A</em>"), opt("b", "B")])
    markupOnly viewList("l", @[opt("a", "A"), opt("b", "\e[1mB")])

  test "a column name and a cell":
    markupOnly viewTable("t", @["<td>a"], @[@["1"]])
    markupOnly viewTable("t", @["a", "b"], @[@["1", "2"], @["3", "\e[0m4"]])

  test "one node with markup in several texts is one violation":
    let n = viewTable("t", @["<p>a", "b"], @[@["<b>1", "\e2"]])
    ck kindsOf(checkPortable(n)) == @[pvMediumMarkup]

suite "portability: the rest of the scan":

  test "a native view is one violation, and its own texts are not read":
    let n = nativeEscape("n", "web", "frame")
    n.text = "<div>\e[0m</div>"
    n.label = "<b>x</b>"
    ck kindsOf(checkPortable(n)) == @[pvNativeEscape]
    ck checkPortable(n).violations[0].detail.contains("'web'")

  test "a reading may not be actuated by either means":
    let t = viewText("t", "x")
    t.activation = {acPointer}
    ck kindsOf(checkPortable(t)) == @[pvActuationOnReading]
    let p = viewProgress("p", 3)
    p.activation = {acKeyboard}
    ck kindsOf(checkPortable(p)) == @[pvActuationOnReading]

  test "a table row longer than its columns is ragged too":
    let n = viewTable("t", @["a", "b"], @[@["1", "2"], @["3", "4", "5"]])
    ck kindsOf(checkPortable(n)) == @[pvStructural]
    ck checkPortable(n).violations[0].detail ==
      "table row 1 has 3 cells against 2 columns"

suite "portability: the reports":

  test "a violation of a node with no id names it <unnamed>":
    let v = Violation(kind: pvStructural, nodeId: "", viewKind: pkButton,
                      detail: "why")
    ck describeViolation(v) ==
      "pvStructural " & vocabularyName(pkButton) & " <unnamed>: why"
    let w = Violation(kind: pvStructural, nodeId: "ok", viewKind: pkButton,
                      detail: "why")
    ck describeViolation(w) ==
      "pvStructural " & vocabularyName(pkButton) & " ok: why"

  test "a failing report counts its violations and lists each under the count":
    let root = viewCollapsible("c", "C", @[viewText("t", "<div>"),
                                            viewButton("", "B")])
    let r = checkPortable(root)
    ck r.nodesVisited == 3
    ck r.violations.len == 2
    let lines = describeReport(r).splitLines()
    ck lines.len == 3
    ck lines[0] == "not portable: 2 violation(s) over 3 nodes"
    ck lines[1] == "  " & describeViolation(r.violations[0])
    ck lines[2] == "  " & describeViolation(r.violations[1])

  test "a passing report says how much it read":
    ck describeReport(checkPortable(viewText("t", "x"))) ==
      "portable: 1 nodes, no violations"

# ---------------------------------------------------------------------------
# Admission
# ---------------------------------------------------------------------------

suite "admission: medium words":

  test "the medium words are the documented list":
    ck MediumWords == @[
      "pixel", "cell", "colour", "color", "click", "hover", "mouse", "pointer",
      "css", "ansi", "dom", "terminal", "browser", "screen", "font", "widget",
      "html", "keyboard", "key", "keys", "draw", "paint", "render"]

  test "words are found in any letter case, in the list's order, once each":
    ck mediumWordsIn("The DOM and a Pixel, a pixel") == @["pixel", "dom"]

  test "the last word of a sentence is a word":
    ck mediumWordsIn("each medium decides how to render") == @["render"]
    ck mediumWordsIn("pixel") == @["pixel"]

  test "letters and digits make one word, so css3 is not css":
    ck mediumWordsIn("css3 and h264 and key2") == newSeq[string]()
    ck mediumWordsIn("a 3d render") == @["render"]

  test "words are whole words, never substrings":
    ck mediumWordsIn("transient keystone fonts") == newSeq[string]()

suite "admission: the verdicts and the recorded rejections":

  test "an admitted entry names the front-ends that have it":
    ck describeAdmission(admission(pkButton)) ==
      vocabularyName(pkButton) &
      ": ADMITTED (front-ends having it: terminal, web, gpui)"

  test "a rejected entry says so, and says when no front-end has it":
    let a = Admission(kind: pkText, frontEnds: {}, admitted: false)
    ck describeAdmission(a) ==
      vocabularyName(pkText) & ": REJECTED (front-ends having it: none)"
    let b = Admission(kind: pkText, frontEnds: {feWeb}, admitted: false)
    ck describeAdmission(b) ==
      vocabularyName(pkText) & ": REJECTED (front-ends having it: web)"

  test "each rejection records which half of the test it fails":
    # (name prefix, fails medium independence, fails existing front-end),
    # as each rejection's own reason states it.
    let expected = @[
      ("Editor", true, false),
      ("Scrubber", true, false),
      ("Frame viewer", true, false),
      ("Graph", true, true),
      ("Split", false, false),
      ("Toolbar", false, false),
      ("Tooltip", true, true),
      ("Drag handle", true, false)]
    ck Rejections.len == expected.len
    for i, row in expected:
      let (prefix, medium, existing) = row
      ck Rejections[i].name.startsWith(prefix)
      ck Rejections[i].failsMediumIndependence == medium
      ck Rejections[i].failsExistingFrontEnd == existing

# ---------------------------------------------------------------------------
# Mappings
# ---------------------------------------------------------------------------

suite "mappings: read out of the table":

  test "the absent entries are exactly the absent cells":
    for fe in FrontEnd:
      for k in ViewKind:
        ck (k in absentEntries(fe)) == (mappingFor(fe, k).status == msAbsent)

  test "no front-end lacks an entry today":
    for fe in FrontEnd:
      ck absentEntries(fe).len == 0
      ck absentEntryNames(fe).len == 0

  test "the summary is a fixed-width table with no trailing padding":
    let lines = mappingSummary().splitLines()
    ck lines.len == 1 + ViewKind.high.ord + 1
    ck lines[0] == "entry               terminal   web        gpui"
    for k in ViewKind:
      var row = vocabularyName(k).alignLeft(20)
      for fe in FrontEnd:
        row.add spelled(mappingFor(fe, k).status).alignLeft(11)
      ck lines[1 + k.ord] == row.strip(leading = false)
    for line in lines:
      ck line == line.strip(leading = false)

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
