## tier4_capture_identity.nim — the pictures a tier-4 verdict judged, named,
## and whether they are still the pictures the capture records name.
##
## A tier-4 verdict names, for each renderer, the capture it was given: the
## invocation identity the capture lane minted when it wrote the PNG, and that
## PNG's SHA-256. With them it names both renderer-binary fingerprints, the
## GPUI capture shim's stamp, the scenario and the viewport. The bundle's
## mtime is still compared, as one field among them. A verdict matches only
## when EVERY field equals what the capture records say now.
##
## Until this module the gate compared the bundle mtime and the viewport
## pixels, and nothing else. So a recapture of a scenario from the same bundle
## (an editor that settled differently), or a rebuilt GPUI binary or shim, left
## an earlier verdict matching a picture nobody had looked at. Why each field:
##
##   * capture id and PNG digest — two captures from one bundle are two
##     pictures, and the bundle's mtime cannot tell them apart;
##   * renderer fingerprints — a rebuilt binary draws a different picture with
##     the same bundle mtime on the other side;
##   * shim stamp — the GPUI binary loads its shim at run time (`{.dynlib.}`),
##     so the binary's own fingerprint says nothing about the shim's inputs;
##   * scenario and viewport — a pair of another scenario, or another size, is
##     another picture.
##
## ## The records
##
## The capture lanes write them beside the answers, one set per scenario:
##
##   `<id>.electron.json`          `provenance.uiBundleMtime`
##   `<id>.electron.capture.json`  `scenario`, `capturePixels`, `captureId`,
##                                 `pngSha256`, `rendererFingerprint`
##   `<id>.gpui.capture.json`      the same five, plus `shimStamp`
##
## A verdict in `src/tests/visual/tier4-review.json` keeps `viewportPixels` and
## `againstUiBundleMtime`, and copies the pair it was given into
## `againstCaptures`: `{scenario, electron: {captureId, pngSha256,
## rendererFingerprint}, gpui: {captureId, pngSha256, rendererFingerprint,
## shimStamp}}`.
##
## ## Absent never matches absent
##
## A field missing on both sides is two failures, not an agreement: a verdict
## that names no capture is a verdict of no particular picture, and a record
## that names none cannot say which picture is current. Identities are also
## checked for shape (32 or 64 hex digits), so two copies of one placeholder
## (`"TBD"`) are not a match either. A lane that could not compute a field
## records why beside it (`<field>Refusal`), and the failure quotes it.
##
## ## Verdicts taken before captures were named
##
## The capture lanes minted no identity before this module existed, so the
## verdicts read before it name none and never can. They are listed, dated and
## owned in `tier4-review.json`'s `capturesUnnamed` block, graded in both
## directions like `knownRed`: an entry holds only while the verdict names no
## capture AND the capture records name none. The first recapture names one,
## which unbinds the verdict: the binding doing its job.
##
## Every proc here returns a value and calls `check` nowhere, so the suites
## that use it keep their own pinned assertion counts.

import std/[algorithm, json, os, sequtils, sets, strutils, times]

const
  CaptureIdHexDigits* = 32
    ## 128 random bits, as `ci/test/plat37_macos_window_capture.nim` mints a
    ## capture id; the PLAT-35 lanes mint theirs the same way.
  DigestHexDigits* = 64
    ## A SHA-256: the PNG digest, both renderer fingerprints and the shim
    ## stamp's input digest.
  RendererNames* = ["electron", "gpui"]
    ## The two capture arms, as `againstCaptures` and the field names spell
    ## them.
  CaptureIdentityKeys* = ["captureId", "pngSha256", "rendererFingerprint"]
    ## What every capture record names about its picture.
  GpuiOnlyIdentityKeys* = ["shimStamp"]
    ## What only the GPUI arm has: a shim loaded at run time.

type
  CaptureManifests* = object
    ## What the capture lanes recorded for one scenario. A record that is not
    ## on disk is `nil`, and the comparison then names every field it would
    ## have held.
    electronAnswers*: JsonNode   ## `<id>.electron.json`
    electronCapture*: JsonNode   ## `<id>.electron.capture.json`
    gpuiCapture*: JsonNode       ## `<id>.gpui.capture.json`

  FieldShape = enum
    fsText       ## a non-empty string
    fsPixels     ## `<width>x<height>`
    fsCaptureId  ## `CaptureIdHexDigits` hex digits
    fsDigest     ## `DigestHexDigits` hex digits

proc readRecord(path: string): JsonNode =
  ## A capture record, or `nil` when the lane wrote none. A record that IS on
  ## disk and does not parse raises, naming the file: a corrupt record is not
  ## an absent one, and `parseJson`'s own message names no file.
  if not fileExists(path): return nil
  try:
    result = parseJson(readFile(path))
  except JsonParsingError as e:
    raise newException(ValueError, path & " is not JSON: " & e.msg)

proc readCaptureManifests*(answerDir, scenario: string): CaptureManifests =
  ## The three records a verdict is compared with for `scenario`, from the
  ## directory the capture lanes write them to. A file that is not there is
  ## `nil`, which the comparison then reports field by field.
  let at = proc (suffix: string): JsonNode =
    readRecord(answerDir / (scenario & suffix))
  CaptureManifests(electronAnswers: at(".electron.json"),
                   electronCapture: at(".electron.capture.json"),
                   gpuiCapture: at(".gpui.capture.json"))

proc member(node: JsonNode; key: string): JsonNode =
  ## `node{key}` that also tolerates a `nil` or non-object `node`.
  if node.isNil or node.kind != JObject: nil else: node{key}

proc text(node: JsonNode): string =
  ## The string a field holds, or "" for anything else (absent, `null`, a
  ## number). A field of the wrong JSON kind is treated as not named.
  if node.isNil or node.kind != JString: "" else: node.getStr

proc captureRecord(current: CaptureManifests; renderer: string): JsonNode =
  if renderer == "electron": current.electronCapture else: current.gpuiCapture

proc identityKeysOf(renderer: string): seq[string] =
  result = @CaptureIdentityKeys
  if renderer == "gpui": result.add @GpuiOnlyIdentityKeys

proc shapeOf(key: string): FieldShape =
  case key
  of "captureId": fsCaptureId
  of "pngSha256", "rendererFingerprint", "shimStamp": fsDigest
  of "capturePixels": fsPixels
  else: fsText

proc wellFormed(value: string; shape: FieldShape): bool =
  case shape
  of fsText:
    value.strip.len > 0
  of fsPixels:
    let parts = value.split('x')
    parts.len == 2 and parts.allIt(it.len > 0 and it.allCharsInSet(Digits))
  of fsCaptureId:
    value.len == CaptureIdHexDigits and value.allCharsInSet(HexDigits)
  of fsDigest:
    value.len == DigestHexDigits and value.allCharsInSet(HexDigits)

proc shapeName(shape: FieldShape): string =
  case shape
  of fsText: "a non-empty string"
  of fsPixels: "a `<width>x<height>` size"
  of fsCaptureId: "a capture id of " & $CaptureIdHexDigits & " hex digits"
  of fsDigest: "a SHA-256 of " & $DigestHexDigits & " hex digits"

proc shown(value: string): string =
  if value.len == 0: "nothing" else: "`" & value & "`"

proc spelled(node: JsonNode): string =
  ## A JSON value as text for a message; `nil` (absent) is "nothing". `$`
  ## alone dereferences a `nil` node.
  if node.isNil: "nothing" else: $node

proc compareField(problems: var seq[string]; name, named, recorded: string;
                  shape: FieldShape; refusal = "") =
  ## One field, both sides. Each side must be well formed on its own before
  ## the two are compared: equality of two absences, or of two placeholders,
  ## is not a match. Every problem line starts with `<name>:`.
  let namedOk = named.wellFormed(shape)
  let recordedOk = recorded.wellFormed(shape)
  if not namedOk:
    problems.add name & ": the verdict names " & shown(named) &
                 ", which is not " & shapeName(shape)
  if not recordedOk:
    var line = name & ": the capture record holds " & shown(recorded) &
               ", which is not " & shapeName(shape)
    if refusal.len > 0: line.add " (the capture lane said: " & refusal & ")"
    problems.add line
  if namedOk and recordedOk and named != recorded:
    problems.add name & ": the verdict names " & shown(named) &
                 ", the capture record holds " & shown(recorded)

proc recordedBundleMtime(current: CaptureManifests): string =
  current.electronAnswers.member("provenance").member("uiBundleMtime").text

proc tier4Mismatches*(scenario: string; review: JsonNode;
                      current: CaptureManifests): seq[string] =
  ## Every field on which the verdict filed under `scenario` and the
  ## capture records for `scenario` disagree, one line per field, each
  ## starting with the field's name. Empty means the verdict is of the
  ## pictures the records name now.
  result = @[]
  let against = review.member("againstCaptures")
  let namedScenario = against.member("scenario").text
  if namedScenario != scenario:
    result.add "scenario: the verdict filed under `" & scenario &
               "` names the captures of " & shown(namedScenario)
  result.compareField("uiBundleMtime",
                      review.member("againstUiBundleMtime").text,
                      current.recordedBundleMtime, fsText)
  for renderer in RendererNames:
    let record = current.captureRecord(renderer)
    let named = against.member(renderer)
    result.compareField(renderer & ".scenario", namedScenario,
                        record.member("scenario").text, fsText)
    result.compareField(renderer & ".capturePixels",
                        review.member("viewportPixels").text,
                        record.member("capturePixels").text, fsPixels)
    for key in identityKeysOf(renderer):
      result.compareField(renderer & "." & key, named.member(key).text,
                          record.member(key).text, shapeOf(key),
                          record.member(key & "Refusal").text)

proc verdictNamesCaptures*(review: JsonNode): bool =
  ## Whether a verdict carries an `againstCaptures` block at all, whatever it
  ## holds. A malformed block is a verdict that tried to name its captures,
  ## and `tier4Mismatches` says what is wrong with it.
  not review.member("againstCaptures").isNil

proc namedCaptures*(current: CaptureManifests): seq[string] =
  ## The capture identities the records for one scenario name, as
  ## `<renderer>.<field>=<value>` lines. Any GPUI capture record names one,
  ## whatever it holds: the PLAT-35 GPUI lane writes none that does not.
  result = @[]
  if not current.gpuiCapture.isNil:
    result.add "gpui.captureId=" &
               spelled(current.gpuiCapture.member("captureId"))
  for key in CaptureIdentityKeys:
    let value = current.electronCapture.member(key)
    if not value.isNil and value.kind != JNull:
      result.add "electron." & key & "=" & $value

proc unnamedVerdictProblems*(scenario: string; review: JsonNode;
                             current: CaptureManifests): seq[string] =
  ## A verdict the `capturesUnnamed` ledger lists: taken before the capture
  ## lanes named their pictures. It must still match everything that was
  ## recorded then (the bundle mtime, the Electron capture's scenario and
  ## pixel size), it must name no capture itself (one that does belongs in
  ## `tier4Mismatches`), and the records must name none: a record that names a
  ## capture names a picture this verdict was not taken against.
  result = @[]
  if review.verdictNamesCaptures:
    result.add "capturesUnnamed: the ledger lists `" & scenario &
               "`, and its verdict names captures. Delete its entry: the " &
               "verdict is graded field by field now"
  let named = current.namedCaptures
  if named.len > 0:
    result.add "capturesUnnamed: the capture records of `" & scenario &
               "` name a capture this verdict was not taken against (" &
               named.join(", ") & "). Re-take the reading against that pair, " &
               "copy its identities into `againstCaptures` and delete the entry"
  result.compareField("uiBundleMtime",
                      review.member("againstUiBundleMtime").text,
                      current.recordedBundleMtime, fsText)
  result.compareField("electron.scenario", scenario,
                      current.electronCapture.member("scenario").text, fsText)
  result.compareField("electron.capturePixels",
                      review.member("viewportPixels").text,
                      current.electronCapture.member("capturePixels").text,
                      fsPixels)

# ---------------------------------------------------------------------------
# The ledger of verdicts taken before captures were named
# ---------------------------------------------------------------------------

const PlaceholderOwners = ["tbd", "unknown", "investigate", "none", "todo"]

proc capturesUnnamedOrEmpty*(doc: JsonNode): JsonNode =
  ## AN ABSENT BLOCK IS AN EMPTY LEDGER, not an absent check: every verdict
  ## must then name its captures.
  if doc.member("capturesUnnamed").isNil:
    return %*{"declaredUnnamed": 0, "scenarios": []}
  doc["capturesUnnamed"]

proc ledgerScenarios*(ledger: JsonNode): seq[string] =
  ## The listed scenario ids, in file order. Anything that is not a string
  ## is kept as its JSON spelling, so `unnamedLedgerProblems` can name it
  ## rather than have it vanish.
  result = @[]
  let listed = ledger.member("scenarios")
  if listed.isNil or listed.kind != JArray: return
  for entry in listed:
    result.add(if entry.kind == JString: entry.getStr else: $entry)

proc isIsoDate(value: string): bool =
  if value.len != 10: return false
  try:
    discard parse(value, "yyyy-MM-dd")
    true
  except TimeParseError:
    false

proc unnamedLedgerProblems*(ledger, reviews: JsonNode): seq[string] =
  ## Everything wrong with the ledger itself, IN BOTH DIRECTIONS: the listed
  ## set must be exactly the set of verdicts that name no captures, its
  ## declared count must be its size, and a non-empty ledger must name an
  ## owner, a remedy with substance and a date.
  result = @[]
  let listedNode = ledger.member("scenarios")
  if listedNode.isNil or listedNode.kind != JArray:
    result.add "capturesUnnamed.scenarios is not a list"
  let listed = ledger.ledgerScenarios
  var listedSet = initHashSet[string]()
  for id in listed:
    if id in listedSet: result.add "capturesUnnamed lists `" & id & "` twice"
    listedSet.incl id
  var unnamed = initHashSet[string]()
  if reviews.isNil or reviews.kind != JObject:
    result.add "there are no reviews to grade the ledger against"
  else:
    for id, review in reviews:
      if not review.verdictNamesCaptures: unnamed.incl id
  for id in toSeq(unnamed - listedSet).sorted:
    result.add "`" & id & "`'s verdict names no captures and the ledger does " &
               "not list it. Copy the pair it was given into `againstCaptures`"
  for id in toSeq(listedSet - unnamed).sorted:
    result.add "the ledger lists `" & id & "`, whose verdict " &
               (if reviews.member(id).isNil: "does not exist"
                else: "names its captures") & ". Delete the entry"
  let declared = ledger.member("declaredUnnamed")
  if declared.isNil or declared.kind != JInt or declared.getInt != listed.len:
    result.add "capturesUnnamed declares " & spelled(declared) & " and lists " &
               $listed.len
  if listed.len > 0:
    for field in ["owner", "remedy"]:
      let v = ledger.member(field).text
      if v.strip.len <= 40 or v.strip.toLowerAscii in PlaceholderOwners:
        result.add "capturesUnnamed." & field & " is " & shown(v) &
                   ", which names nobody and nothing to do"
    let expires = ledger.member("expiresOn").text
    if not expires.isIsoDate:
      result.add "capturesUnnamed.expiresOn is " & shown(expires) &
                 ", not a yyyy-MM-dd date"

proc ledgerExpired*(ledger: JsonNode; today: string): bool =
  ## Whether the ledger's permission has run out on `today` (`yyyy-MM-dd`).
  ## An EMPTY ledger cannot expire: a permission nobody is using cannot run
  ## out. A non-empty one with no readable date has expired, so a typo cannot
  ## extend it.
  if ledger.ledgerScenarios.len == 0: return false
  let expires = ledger.member("expiresOn").text
  if not expires.isIsoDate or not today.isIsoDate: return true
  today > expires
