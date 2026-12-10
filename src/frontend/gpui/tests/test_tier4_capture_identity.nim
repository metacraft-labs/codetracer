## test_tier4_capture_identity.nim — a tier-4 verdict matches the pictures it
## judged, by their names, and nothing weaker.
##
## The reproducer of the defect this file was written for: copy the six current
## verdicts out of `src/tests/visual/tier4-review.json`, bind each to the
## capture pair it was given, then replace ONE scenario's GPUI capture in the
## manifest with a second capture of the same scenario from the same bundle.
## The bundle mtime is unchanged, so a comparison of the mtime alone still
## matches; the verdict must not.
##
## No mocks: the verdicts are the committed ones, read from the tree. The
## capture identities are test literals, because no capture the committed
## verdicts judged was ever given one.

import std/[json, os, sequtils, strutils, unittest]
import ../../../common/assertion_tally
import ./tier4_capture_identity

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 44

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  ReviewRel = "src/tests/visual/tier4-review.json"
  ScenarioRel = "src/tests/visual/scenarios.json"
  RecordDir = "src/tests/visual/answers"
    ## Where the capture lanes write the records a verdict is compared with.
    ## Read here, never written: `ci/test/plat35-answer-independence.sh`
    ## grades this file as a read-only comparator because it names that
    ## directory.

let reviewDoc = parseJson(readFile(ReviewRel))
let scenarioDoc = parseJson(readFile(ScenarioRel))

proc hexOf(tag: char; n, width: int): string =
  ## A well-formed identity of `width` hex digits, distinct per `(tag, n)`.
  ## `tag` is itself a hex digit, so the whole string is hex.
  repeat(tag, width - 4) & toHex(n, 4).toLowerAscii

proc capture(renderer: string; scenarioIndex, invocation: int): JsonNode =
  ## What a capture lane records for one invocation: a fresh capture id and
  ## the digest of the PNG it wrote. The fingerprint is the renderer build's,
  ## which two invocations from one build share.
  let tag = if renderer == "electron": 'e' else: 'a'
  result = %*{
    "captureId": hexOf(tag, scenarioIndex * 16 + invocation, 32),
    "pngSha256": hexOf('d', ord(tag) * 256 + scenarioIndex * 16 + invocation,
                       64),
    "rendererFingerprint": hexOf('f', ord(tag), 64),
  }
  if renderer == "gpui":
    result["shimStamp"] = %hexOf('5', 1, 64)

proc manifests(id, viewportPixels, bundleMtime: string;
               scenarioIndex: int;
               electronRun = 1, gpuiRun = 1): CaptureManifests =
  ## The three records a capture of `id` leaves in the answers directory.
  result.electronAnswers = %*{"provenance": {"uiBundleMtime": bundleMtime}}
  result.electronCapture = capture("electron", scenarioIndex, electronRun)
  result.electronCapture["scenario"] = %id
  result.electronCapture["capturePixels"] = %viewportPixels
  result.gpuiCapture = capture("gpui", scenarioIndex, gpuiRun)
  result.gpuiCapture["scenario"] = %id
  result.gpuiCapture["capturePixels"] = %viewportPixels

proc bindTo(review: JsonNode; id: string; current: CaptureManifests): JsonNode =
  ## The verdict as its reviewer records it: a copy of the pair's identities.
  result = review.copy
  var gpui = newJObject()
  for key in ["captureId", "pngSha256", "rendererFingerprint", "shimStamp"]:
    gpui[key] = current.gpuiCapture[key]
  var electron = newJObject()
  for key in ["captureId", "pngSha256", "rendererFingerprint"]:
    electron[key] = current.electronCapture[key]
  result["againstCaptures"] = %*{"scenario": id, "electron": electron,
                                 "gpui": gpui}

type Bound = object
  id: string
  index: int
  verdict: JsonNode
  current: CaptureManifests

proc copyTheSixVerdicts(): seq[Bound] =
  ## Every committed verdict, bound to a pair captured from the build it names.
  result = @[]
  var index = 0
  for s in scenarioDoc["scenarios"]:
    let id = s["id"].getStr
    let review = reviewDoc["reviews"][id]
    let current = manifests(id, review["viewportPixels"].getStr,
                            review["againstUiBundleMtime"].getStr, index)
    result.add Bound(id: id, index: index, verdict: review.bindTo(id, current),
                     current: current)
    inc index

proc names(problems: seq[string]; field: string): bool =
  problems.anyIt(it.startsWith(field & ":"))

let bound = copyTheSixVerdicts()

suite "the reproducer: a recapture from the same bundle unbinds the verdict":

  test "the six copied verdicts match the pairs they were given":
    ck bound.len == 6
    ck bound.len == reviewDoc["expectedReviewedScenarios"].getInt
    var allMatch = true
    for b in bound:
      let problems = tier4Mismatches(b.id, b.verdict, b.current)
      for p in problems: checkpoint(b.id & ": " & p)
      if problems.len > 0: allMatch = false
    ck allMatch

  test "a second GPUI capture of one scenario from the same bundle fails by name":
    let target = bound[1]
    var recaptured = target.current
    recaptured.gpuiCapture = target.current.gpuiCapture.copy
    let second = capture("gpui", target.index, 2)
    recaptured.gpuiCapture["captureId"] = second["captureId"]
    recaptured.gpuiCapture["pngSha256"] = second["pngSha256"]
    # THE CONDITION THE DEFECT NEEDS: the bundle did not move.
    ck recaptured.electronAnswers["provenance"]["uiBundleMtime"] ==
       target.verdict["againstUiBundleMtime"]
    let problems = tier4Mismatches(target.id, target.verdict, recaptured)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.captureId")
    ck problems.names("gpui.pngSha256")
    # Nothing the second capture did not change is blamed.
    ck problems.len == 2
    # And the other five verdicts still match their own pairs.
    var othersMatch = true
    for b in bound:
      if b.id == target.id: continue
      if tier4Mismatches(b.id, b.verdict, b.current).len > 0:
        othersMatch = false
    ck othersMatch

  test "a changed GPUI binary fails by name":
    let target = bound[3]
    var rebuilt = target.current
    rebuilt.gpuiCapture = target.current.gpuiCapture.copy
    rebuilt.gpuiCapture["rendererFingerprint"] = %hexOf('b', 7, 64)
    let problems = tier4Mismatches(target.id, target.verdict, rebuilt)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.rendererFingerprint")
    ck problems.len == 1

  test "a changed GPUI capture shim fails by name":
    let target = bound[4]
    var restamped = target.current
    restamped.gpuiCapture = target.current.gpuiCapture.copy
    restamped.gpuiCapture["shimStamp"] = %hexOf('c', 9, 64)
    let problems = tier4Mismatches(target.id, target.verdict, restamped)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.shimStamp")
    ck problems.len == 1

  test "a second Electron capture from the same bundle fails by name":
    let target = bound[0]
    var recaptured = target.current
    recaptured.electronCapture = target.current.electronCapture.copy
    let second = capture("electron", target.index, 2)
    recaptured.electronCapture["captureId"] = second["captureId"]
    recaptured.electronCapture["pngSha256"] = second["pngSha256"]
    let problems = tier4Mismatches(target.id, target.verdict, recaptured)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("electron.captureId")
    ck problems.names("electron.pngSha256")

proc withoutIdentities(current: CaptureManifests): CaptureManifests =
  ## The records as the lanes wrote them before they named their pictures:
  ## the Electron capture's scenario and pixel size, and no GPUI record.
  result.electronAnswers = current.electronAnswers.copy
  result.electronCapture = %*{
    "scenario": current.electronCapture["scenario"],
    "capturePixels": current.electronCapture["capturePixels"]}
  result.gpuiCapture = nil

suite "every field is compared, and absent never matches absent":

  test "a verdict naming no captures matches nothing, not even records naming none":
    let target = bound[2]
    let unnamed = reviewDoc["reviews"][target.id]
    let bare = target.current.withoutIdentities
    let problems = tier4Mismatches(target.id, unnamed, bare)
    for p in problems: checkpoint(target.id & ": " & p)
    var everyIdentityNamed = problems.names("scenario")
    for renderer in RendererNames:
      for key in CaptureIdentityKeys:
        if not problems.names(renderer & "." & key):
          checkpoint("not blamed: " & renderer & "." & key)
          everyIdentityNamed = false
    for key in ["gpui.scenario", "gpui.capturePixels", "gpui.shimStamp"]:
      if not problems.names(key):
        checkpoint("not blamed: " & key)
        everyIdentityNamed = false
    ck everyIdentityNamed
    # The fields that DO agree are not blamed: the problems are about names.
    ck not problems.names("uiBundleMtime")
    ck not problems.names("electron.capturePixels")

  test "two copies of one placeholder are not a match":
    let target = bound[5]
    var verdict = target.verdict.copy
    verdict["againstCaptures"]["gpui"]["captureId"] = %"TBD"
    var current = target.current
    current.gpuiCapture = target.current.gpuiCapture.copy
    current.gpuiCapture["captureId"] = %"TBD"
    let problems = tier4Mismatches(target.id, verdict, current)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.captureId")
    # Both sides are refused, each on its own.
    ck problems.filterIt(it.startsWith("gpui.captureId:")).len == 2

  test "the captures of another scenario do not match":
    let target = bound[2]
    var current = target.current
    current.gpuiCapture = target.current.gpuiCapture.copy
    current.gpuiCapture["scenario"] = %bound[3].id
    let problems = tier4Mismatches(target.id, target.verdict, current)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.scenario")
    # A verdict filed under one scenario naming another's pair.
    let misfiled = tier4Mismatches(bound[3].id, target.verdict, target.current)
    for p in misfiled: checkpoint(bound[3].id & ": " & p)
    ck misfiled.names("scenario")

  test "the bundle mtime is still one of the fields":
    let target = bound[1]
    var current = target.current
    current.electronAnswers = %*{"provenance": {
      "uiBundleMtime": "2099-01-01T00:00:00.000Z"}}
    let problems = tier4Mismatches(target.id, target.verdict, current)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("uiBundleMtime")
    ck problems.len == 1

  test "the GPUI capture's size is compared with the verdict's viewport":
    let target = bound[0]
    var current = target.current
    current.gpuiCapture = target.current.gpuiCapture.copy
    current.gpuiCapture["capturePixels"] = %"1923x1082"
    let problems = tier4Mismatches(target.id, target.verdict, current)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.names("gpui.capturePixels")
    ck problems.len == 1

  test "a field the capture lane could not compute is refused with its reason":
    let target = bound[4]
    var current = target.current
    current.gpuiCapture = target.current.gpuiCapture.copy
    current.gpuiCapture["rendererFingerprint"] = newJNull()
    current.gpuiCapture["rendererFingerprintRefusal"] =
      %"build/bin/codetracer-gpui-window is not a file"
    let problems = tier4Mismatches(target.id, target.verdict, current)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.anyIt(it.startsWith("gpui.rendererFingerprint:") and
                      "is not a file" in it)

suite "verdicts taken before the captures were named":

  test "the committed ledger lists exactly the verdicts that name no captures":
    let problems = unnamedLedgerProblems(capturesUnnamedOrEmpty(reviewDoc),
                                         reviewDoc["reviews"])
    for p in problems: checkpoint(p)
    ck problems.len == 0

  test "an unnamed verdict holds while neither side names a capture":
    let target = bound[2]
    let problems = unnamedVerdictProblems(target.id,
      reviewDoc["reviews"][target.id], target.current.withoutIdentities)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.len == 0

  test "a recapture of either arm unbinds an unnamed verdict":
    let target = bound[3]
    let unnamed = reviewDoc["reviews"][target.id]
    var electronRecaptured = target.current.withoutIdentities
    electronRecaptured.electronCapture["captureId"] =
      target.current.electronCapture["captureId"]
    let afterElectron = unnamedVerdictProblems(target.id, unnamed,
                                               electronRecaptured)
    for p in afterElectron: checkpoint(target.id & ": " & p)
    ck afterElectron.names("capturesUnnamed")
    var gpuiRecaptured = target.current.withoutIdentities
    gpuiRecaptured.gpuiCapture = target.current.gpuiCapture
    let afterGpui = unnamedVerdictProblems(target.id, unnamed, gpuiRecaptured)
    for p in afterGpui: checkpoint(target.id & ": " & p)
    ck afterGpui.names("capturesUnnamed")

  test "an unnamed verdict still answers to its bundle mtime and pixel size":
    let target = bound[0]
    let unnamed = reviewDoc["reviews"][target.id]
    var moved = target.current.withoutIdentities
    moved.electronAnswers = %*{"provenance": {
      "uiBundleMtime": "2099-01-01T00:00:00.000Z"}}
    ck unnamedVerdictProblems(target.id, unnamed, moved).names("uiBundleMtime")
    var resized = target.current.withoutIdentities
    resized.electronCapture["capturePixels"] = %"1923x1082"
    ck unnamedVerdictProblems(target.id, unnamed, resized).names(
      "electron.capturePixels")

  test "a listed verdict that names its captures must leave the ledger":
    let target = bound[1]
    let problems = unnamedVerdictProblems(target.id, target.verdict,
                                          target.current.withoutIdentities)
    for p in problems: checkpoint(target.id & ": " & p)
    ck problems.anyIt(it.startsWith("capturesUnnamed:") and
                      "Delete its entry" in it)

  test "the ledger is graded in both directions, counted and attributed":
    let reviews = %*{"named": {"againstCaptures": {}}, "unnamed": {}}
    let owned = %*{"owner": repeat("an owner with a name and a reason ", 2),
                   "remedy": repeat("recapture both arms, then re-read ", 2),
                   "expiresOn": "2027-02-28"}
    var wrong = owned.copy
    wrong["scenarios"] = %*["named"]
    wrong["declaredUnnamed"] = %1
    let both = unnamedLedgerProblems(wrong, reviews)
    for p in both: checkpoint(p)
    ck both.anyIt("`unnamed`" in it) and both.anyIt("`named`" in it)
    var twice = owned.copy
    twice["scenarios"] = %*["unnamed", "unnamed"]
    twice["declaredUnnamed"] = %2
    ck unnamedLedgerProblems(twice, reviews).anyIt("twice" in it)
    var miscounted = owned.copy
    miscounted["scenarios"] = %*["unnamed"]
    miscounted["declaredUnnamed"] = %3
    ck unnamedLedgerProblems(miscounted, reviews).anyIt("declares" in it)
    var unowned = miscounted.copy
    unowned["declaredUnnamed"] = %1
    unowned["owner"] = %"TBD"
    let ownerless = unnamedLedgerProblems(unowned, reviews)
    for p in ownerless: checkpoint(p)
    ck ownerless.len == 1 and "owner" in ownerless[0]

  test "only a ledger in use expires":
    let empty = %*{"declaredUnnamed": 0, "scenarios": [],
                   "expiresOn": "2026-12-31"}
    ck not ledgerExpired(empty, "2027-01-01")
    let inUse = %*{"declaredUnnamed": 1, "scenarios": ["a"],
                   "expiresOn": "2026-12-31"}
    ck ledgerExpired(inUse, "2027-01-01")
    ck not ledgerExpired(inUse, "2026-12-31")
    var undated = inUse.copy
    undated["expiresOn"] = %"end of the year"
    ck ledgerExpired(undated, "2026-01-01")

suite "the committed verdicts, against the committed capture records":

  test "a scenario with no records on disk reads as nothing at all":
    let nowhere = readCaptureManifests(RecordDir / "no-such-directory",
                                       bound[0].id)
    ck nowhere.electronAnswers.isNil and nowhere.electronCapture.isNil and
       nowhere.gpuiCapture.isNil

  test "every committed verdict holds against the records the gate reads":
    # THE PREDICATE THE PLAT-35 SUITE'S TIER-4 CASE APPLIES, with the
    # committed ledger choosing the branch, run here because that suite needs
    # a GPUI shim, an engine and a recording, and this file needs none of
    # them. A recapture that was not re-read is red in both places.
    let listed = ledgerScenarios(capturesUnnamedOrEmpty(reviewDoc))
    var holds = true
    var graded = 0
    for b in bound:
      let current = readCaptureManifests(RecordDir, b.id)
      if current.electronAnswers.isNil:
        checkpoint(b.id & ": " & RecordDir & " holds no `" & b.id &
                   ".electron.json`")
        holds = false
      let review = reviewDoc["reviews"][b.id]
      let problems =
        if b.id in listed: unnamedVerdictProblems(b.id, review, current)
        else: tier4Mismatches(b.id, review, current)
      for p in problems: checkpoint(b.id & ": " & p)
      if problems.len > 0: holds = false
      inc graded
    ck graded == reviewDoc["expectedReviewedScenarios"].getInt
    ck holds

whenEveryTestRan "every case ran":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
