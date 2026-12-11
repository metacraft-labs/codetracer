## common/value_comparison.nim — what the scratchpad's "is this the same value?"
## asks, and which comparison answers it.
##
## Project-Definitions §7: "The scratchpad compares values. A project may know a
## better comparison than a structural diff: two matrices differ by tolerance,
## two timestamps by skew, two graphs by isomorphism rather than by node order."
##
## A project says which comparison applies to a type in two ways, and this module
## is where both meet a pair of recorded values:
##
##   * it SELECTS one CodeTracer ships, in `.codetracer/scratchpad.toml`
##     (`DiffSelection`: `structural`, `numeric-tolerance` with its `tolerance`,
##     `unordered-set`, `text-lines`) — data, read by `compareValues` below;
##   * it SUPPLIES one, in `.codetracer/diff.wasm`, behind the per-repository
##     trust grant — code, run by `project_executables.diffWith`, which this
##     module calls through `compareWithDefinition`.
##
## ## THE TWO PACKAGES STILL DO NOT SEE EACH OTHER
##
## `common/project_definitions/` reads declarations and knows nothing about
## values; `common/value_presentation/` renders values and knows nothing about
## declarations. `value_visualisers.nim` is the one crossing for presentation;
## this is the one crossing for comparison, and it is the same shape: it takes a
## declaration and a value and hands back an answer, and it performs no I/O.
##
## ## TOTAL AND BOUNDED
##
## §7's extra requirement — "a diff algorithm must be total and bounded" — holds
## for the algorithms CodeTracer ships as well as for a project's. Every walk
## below is charged against `MaxComparisonWork` nodes; a pair too large to
## compare within it is answered by the canonical renderings of the two values
## (`executableInputOf`, the same bounded rendering an executable comparison is
## handed), and the answer says so.
##
## ## A VERDICT OVER A PREFIX SAYS SO (§7.1)
##
## A project's version-2 comparison is handed each value encoded up to
## `MaxExecutableInputBytes` and depth 8. When the host cut either value, the
## module's `0` covers only the bytes it was handed, and reporting it as
## "equal" would claim the host compared what it never encoded — a
## 2,000-element sequence that differs at element 1,742 would read as equal.
## So `Comparison.prefixBytes` carries N, `describe` says "equal over the
## first N bytes", and `compareInFull` is the "Compare in full" behind it:
## both WHOLE values, the input and depth bounds lifted for that one call,
## bounded instead by the room the module's memory leaves for input — above
## its data and scratch, below the scratch kept above the inputs
## (`project_executables.wholeInputRoom`) — and an allowance scaled to the
## input. A non-zero answer over a prefix is plainly "different", because
## a difference inside the prefix is a real one.

import std/[algorithm, strutils]

import ./executable_value_abi
import ./project_definitions
import ./project_executables
import ./project_trust
import ./value_presentation

type
  ComparisonVerdict* = enum
    cvEqual = "equal"
    cvDifferent = "different"

  Comparison* = object
    verdict*: ComparisonVerdict
    algorithm*: string
      ## Which comparison answered, in the words a reader is shown:
      ## `structural`, `numeric-tolerance 0.01`, `unordered-set`, `text-lines`,
      ## or `project code (.codetracer/diff.wasm)`.
    selectedBy*: string
      ## `<file>#<order>` of the declaration that chose it, or "" when nothing
      ## did and the structural comparison is the default.
    note*: string
      ## Why the answer is not the one the project asked for, when it is not:
      ## a definition that trapped, ran out of work or was revoked, and the
      ## comparison that answered instead. "" otherwise.
    prefixBytes*: int
      ## §7.1: when the project's code answered over inputs the host CUT,
      ## N — the encoded length of the shorter input — which is all the answer
      ## covers. 0 when both inputs were the whole values. An `equal` verdict
      ## with a prefix is "equal over the first N bytes" (`prefixOnly`); a
      ## `different` one is plainly different.

  FullComparisonPlan* = object
    ## "Compare in full", prepared: both WHOLE values encoded for the module
    ## and the allowance the run gets, or why there is nothing to run. Pure
    ## data, so a host can prepare it where the values are and run it
    ## elsewhere (`runFullComparison`).
    name*: string
      ## What the values are called where the user sees them (a pinned
      ## expression), for the refusal; "" when the caller has no name.
    valueA*, valueB*: string
      ## The whole encodings (`executable_value_abi.encodeWholeValue`).
    work*: int
      ## `scaledWork` of the larger input.
    tooLarge*: bool
      ## The whole values do not fit what the module can be handed.
    refusal*: string
      ## Why nothing will run: "" when the plan can be run.

  FullComparison* = object
    ## What "Compare in full" produced.
    answered*: bool
      ## The project's code answered over both whole values, and
      ## `comparison` is the verdict that replaces the prefix-only one.
    comparison*: Comparison
    tooLarge*: bool
      ## The values were reported as too large to compare in full; nothing ran.
    refusal*: string
      ## When it did not answer: the values named and why — too large for the
      ## module's memory, or §7's offender and what it did. The prefix-only
      ## answer stays the one shown.
    spent*: int
    bound*: int
      ## The run's allowance: `MaxExecutableWork` scaled by the input.

const
  MaxComparisonWork* = 100_000
    ## Nodes one comparison may visit across BOTH values. Ten times the largest
    ## rendering ever measured in this repository (a 600-entry mapping) and far
    ## below anything that would stall a pane.

func diffMatches(d: DiffSelection; v: PValue): bool =
  if v.isNil: return false
  if d.matchKind == mkShape: shapeMatches(d.match, v)
  else: typeMatches(d.matchKind, d.match, "", v.typeName, "")

func selectDiff*(loaded: LoadedProjectDefinitions; v: PValue;
                 found: var DiffSelection): bool =
  ## The declaration that governs values of `typeName`, if any.
  ##
  ## THE USER'S OWN SELECTION FIRST, then the project's — the order
  ## `value_visualisers` gives the two origins, for its reason (a user's own
  ## definition is a decision about their own screen). Within each, the order
  ## `load.rankDiffs` already put them in: the nearer scope, then the longer
  ## match, then declaration order.
  ## A selection matches by the value's type name or, with
  ## `matchKind = "shape"`, by its members (§5.3).
  for d in loaded.user.diffs:
    if d.diffMatches(v):
      found = d
      return true
  for d in loaded.project.diffs:
    if d.diffMatches(v):
      found = d
      return true
  false

func parseTolerance*(s: string): float =
  ## The selection's `tolerance`. PLAT-11's parser has already admitted it
  ## through `parse.boundedTolerance`, so the closed grammar holds; a value that
  ## still does not parse compares with a tolerance of zero, which is the
  ## structural comparison and never a looser one.
  try:
    result = parseFloat(s)
  except ValueError:
    result = 0.0
  if result < 0: result = 0.0

type
  Walk = object
    work: int
    exhausted: bool

func numberOf(v: PValue; dest: var float): bool =
  if v.isNil or v.kind notin {pvkInt, pvkFloat}: return false
  try:
    dest = parseFloat(v.text.strip())
    true
  except ValueError:
    false

func sameScalar(a, b: PValue): bool =
  a.kind == b.kind and a.typeName == b.typeName and a.text == b.text and
    a.enumName == b.enumName and a.variantName == b.variantName and
    a.mediaType == b.mediaType and a.mediaBytes == b.mediaBytes

func equalWalk(a, b: PValue; tolerance: float; useTolerance: bool;
               depth: int; w: var Walk): bool =
  ## Structural equality, with numeric leaves compared within `tolerance` when
  ## `useTolerance` is set. Charged one unit per node pair.
  inc w.work
  if w.work > MaxComparisonWork:
    w.exhausted = true
    return false
  if a.isNil or b.isNil: return a.isNil and b.isNil
  if depth > 32:
    w.exhausted = true
    return false
  if useTolerance:
    var x, y: float
    if numberOf(a, x) and numberOf(b, y):
      return abs(x - y) <= tolerance
  if not sameScalar(a, b): return false
  if a.members.len != b.members.len or a.entries.len != b.entries.len:
    return false
  for i in 0 ..< a.members.len:
    if a.members[i].label != b.members[i].label: return false
    if not equalWalk(a.members[i].value, b.members[i].value, tolerance,
                     useTolerance, depth + 1, w):
      return false
  for i in 0 ..< a.entries.len:
    if not equalWalk(a.entries[i].key, b.entries[i].key, tolerance,
                     useTolerance, depth + 1, w):
      return false
    if not equalWalk(a.entries[i].val, b.entries[i].val, tolerance,
                     useTolerance, depth + 1, w):
      return false
  if (a.target.isNil) != (b.target.isNil): return false
  if not a.target.isNil:
    return equalWalk(a.target, b.target, tolerance, useTolerance, depth + 1, w)
  true

func canonical(v: PValue): string =
  if v.isNil: "" else: executableInputOf(v)

func memberSet(v: PValue): seq[string] =
  for m in v.members:
    result.add canonical(m.value)
  result.sort()

func linesOf(s: string): seq[string] =
  for l in s.replace("\r\n", "\n").split('\n'):
    result.add l.strip(leading = false)
  while result.len > 0 and result[^1].len == 0:
    result.setLen(result.len - 1)

func verdictOf(equal: bool): ComparisonVerdict =
  if equal: cvEqual else: cvDifferent

func structuralOf(a, b: PValue; c: var Comparison) =
  var w = Walk()
  let eq = equalWalk(a, b, 0.0, false, 0, w)
  if w.exhausted:
    c.verdict = verdictOf(canonical(a) == canonical(b))
    c.note = "the two values are larger than one comparison may walk (" &
      $MaxComparisonWork & " nodes); their renderings were compared instead"
  else:
    c.verdict = verdictOf(eq)

func compareValues*(a, b: PValue; selection: DiffSelection;
                    selected: bool): Comparison =
  ## Compare two recorded values the way `selection` says, or structurally
  ## when nothing was `selected`.
  ##
  ## TOTAL: every algorithm has an answer for every pair, and a pair the
  ## algorithm does not apply to (an unordered-set selection over two scalars,
  ## a text-lines selection over two records) is compared structurally, with a
  ## note saying so rather than a refusal.
  result.algorithm = $daStructural
  if not selected:
    structuralOf(a, b, result)
    return
  result.selectedBy = selection.file & "#" & $selection.order
  case selection.algorithm
  of daStructural:
    structuralOf(a, b, result)
  of daNumericTolerance:
    let tol = parseTolerance(selection.tolerance)
    result.algorithm = $daNumericTolerance & " " & selection.tolerance
    var w = Walk()
    let eq = equalWalk(a, b, tol, true, 0, w)
    if w.exhausted:
      result.verdict = verdictOf(canonical(a) == canonical(b))
      result.note = "the two values are larger than one comparison may " &
        "walk (" & $MaxComparisonWork & " nodes); their renderings were " &
        "compared exactly instead"
    else:
      result.verdict = verdictOf(eq)
  of daUnorderedSet:
    result.algorithm = $daUnorderedSet
    if a.isNil or b.isNil or a.kind != pvkSequence or b.kind != pvkSequence:
      structuralOf(a, b, result)
      result.note = "'" & $daUnorderedSet & "' compares sequences; these " &
        "values are not both sequences, so they were compared structurally"
    else:
      result.verdict = verdictOf(a.typeName == b.typeName and
                                 memberSet(a) == memberSet(b))
  of daTextLines:
    result.algorithm = $daTextLines
    if a.isNil or b.isNil or a.kind notin {pvkString, pvkCString} or
       b.kind notin {pvkString, pvkCString}:
      structuralOf(a, b, result)
      result.note = "'" & $daTextLines & "' compares text; these values are " &
        "not both strings, so they were compared structurally"
    else:
      result.verdict = verdictOf(linesOf(a.text) == linesOf(b.text))

func prefixOnly*(c: Comparison): bool =
  ## Whether `c` is §7.1's prefix-only answer — "equal over the first N
  ## bytes" — which is the one answer "Compare in full" is offered beside.
  c.verdict == cvEqual and c.prefixBytes > 0

func projectCode(d: ExecutableDefinition): string =
  "project code (" & d.file & ")"

func compareWithDefinition*(d: ExecutableDefinition; trust: ProjectTrustLedger;
                            a, b: PValue): Comparison =
  ## §7's executable tier over two recorded values: hand the project's module
  ## the two values — as trees when it speaks ABI version 2, as their
  ## canonical renderings otherwise — and let it decide.
  ##
  ## A TREE THE HOST CUT IS SAID TO BE CUT: when either version-2 input is
  ## truncated, the module's answer holds over the shorter input's
  ## `prefixBytes` (§7.1), and `describe` says so.
  ##
  ## THE FALLBACK IS `diffWith`'s OWN — the bounded run, the offender named,
  ## the structural verdict over the same two inputs — and the note carries
  ## every problem it reported, so a comparison that trapped says so in the
  ## pane that shows the answer.
  # ABI version 2 when the module speaks it: both values as trees.
  let (va, vb) =
    if d.takesStructuredValues: (encodeStructuredValue(a), encodeStructuredValue(b))
    else: ("", "")
  let answer = d.diffWith(trust, canonical(a), canonical(b), valueA = va,
                          valueB = vb)
  result.verdict =
    if answer.verdict == dvEqual: cvEqual else: cvDifferent
  if answer.fromDefinition:
    result.algorithm = projectCode(d)
    result.selectedBy = d.file
    if va.len > 0 and vb.len > 0 and
       not (encodingIsComplete(va) and encodingIsComplete(vb)):
      result.prefixBytes = min(va.len, vb.len)
  else:
    result.algorithm = $daStructural
    var why: seq[string] = @[]
    for p in answer.problems: why.add render(p)
    result.note = "the project's comparison " & answer.offender &
      " did not answer, so the structural comparison did" &
      (if why.len > 0: ": " & why.join("; ") else: "")

func subjectOf(name: string): string =
  if name.len > 0: "'" & name & "'" else: "these values"

func tooLargeText(name: string; d: ExecutableDefinition;
                  a, b: AbiEncoding; room: int): string =
  ## Why two whole values cannot be handed to `d`, naming the values, the
  ## module and every bound they met.
  var why: seq[string] = @[]
  let cuts = a.cuts + b.cuts
  if acBudget in cuts or not d.wholeInputsFit([a.bytes.len, b.bytes.len]):
    why.add "their whole encodings need more than the " & $room &
      " bytes of input its memory leaves (" & $d.module.memoryPages &
      " page(s) of " & $WasmPageSize & " bytes, less its data and the " &
      $WholeCallScratchBytes & " bytes of scratch kept for it below and " &
      "above the inputs)"
  if acField in cuts:
    why.add "a type name, text or label is longer than the " &
      $MaxWholeValueField & " bytes one field can carry"
  if acCount in cuts:
    why.add "a container has more than the " & $MaxAbiCount &
      " members one count can say"
  if acDepth in cuts:
    why.add "they nest deeper than " & $MaxWholeValueDepth & " levels"
  subjectOf(name) & " is too large to compare in full with " & d.file & ": " &
    why.join("; ")

func planFullComparison*(d: ExecutableDefinition; a, b: PValue;
                         name = ""): FullComparisonPlan =
  ## "Compare in full", prepared: `a` and `b` encoded WHOLE, with the input and
  ## depth bounds lifted (`encodeWholeValue`), into no more than the room its
  ## memory leaves for input (`wholeInputRoom`), and the allowance scaled to
  ## the larger.
  ##
  ## A pair that does not fit is refused here — "too large to compare in
  ## full", naming the values and the bound they met — and nothing runs. The
  ## encoding stops at the module's room, so a refused value is never built
  ## larger than that.
  result.name = name
  if not d.takesStructuredValues:
    result.refusal = subjectOf(name) & " cannot be compared in full: " &
      d.file & " exports no '" & DiffValueExport & "', so it is handed " &
      "renderings rather than values"
    return
  let room = d.wholeInputRoom
  let ea = encodeWholeValue(a, room)
  let eb = encodeWholeValue(b, room)
  if ea.cuts.len > 0 or eb.cuts.len > 0 or
     not d.wholeInputsFit([ea.bytes.len, eb.bytes.len]):
    result.tooLarge = true
    result.refusal = tooLargeText(name, d, ea, eb, room)
    return
  result.valueA = ea.bytes
  result.valueB = eb.bytes
  result.work = scaledWork(max(ea.bytes.len, eb.bytes.len))

func runFullComparison*(d: ExecutableDefinition; trust: ProjectTrustLedger;
                        plan: FullComparisonPlan): FullComparison =
  ## Run a plan `planFullComparison` made. The grant is asked again
  ## (`diffWholeValues`), so a revocation between the request and the run
  ## stops it; a module that traps or exhausts the scaled allowance is named
  ## as §7 says, and nothing replaces the prefix answer.
  result.tooLarge = plan.tooLarge
  if plan.refusal.len > 0:
    result.refusal = plan.refusal
    return
  let answer = d.diffWholeValues(trust, plan.valueA, plan.valueB, plan.work)
  result.spent = answer.spent
  result.bound = answer.bound
  if not answer.fromDefinition:
    var why: seq[string] = @[]
    for p in answer.problems: why.add render(p)
    result.refusal = subjectOf(plan.name) & " was not compared in full: " &
      "the project's comparison " & answer.offender & " did not answer" &
      (if why.len > 0: ": " & why.join("; ") else: "")
    return
  result.answered = true
  result.comparison = Comparison(
    verdict: (if answer.verdict == dvEqual: cvEqual else: cvDifferent),
    algorithm: projectCode(d), selectedBy: d.file,
    note: "compared in full")

func compareInFull*(d: ExecutableDefinition; trust: ProjectTrustLedger;
                    a, b: PValue; name = ""): FullComparison =
  ## §7.1's "Compare in full", whole: both values encoded without the input
  ## and depth bounds, written where the module's memory contract leaves room
  ## for them and run under the scaled allowance. `name` is what the user calls the values, so a refusal names
  ## them.
  d.runFullComparison(trust, planFullComparison(d, a, b, name))

func describe*(c: Comparison): string =
  ## One line for the pane: the verdict, the comparison that reached it, and
  ## the fallback when there was one. A prefix-only answer names the prefix
  ## it covers — "equal over the first N bytes" — rather than a plain "equal"
  ## (§7.1).
  result =
    if c.prefixOnly:
      "= equal over the first " & $c.prefixBytes & " bytes by " & c.algorithm
    else:
      (if c.verdict == cvEqual: "= " else: "≠ ") & $c.verdict & " by " &
        c.algorithm
  if c.selectedBy.len > 0: result.add " (" & c.selectedBy & ")"
  if c.note.len > 0: result.add " — " & c.note
