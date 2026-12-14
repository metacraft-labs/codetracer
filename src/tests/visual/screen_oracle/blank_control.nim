## The NEGATIVE CONTROL of the window capture lanes, as the readers take it.
##
## `ci/lib/gpui-window-capture.sh` writes one of two controls into a run
## directory:
##
##   * `blank.ppm` — Linux: the headless compositor's output before any
##     window exists. A reader reads it like any frame and must find nothing
##     on it.
##   * `blank.capture.json` with NO `blank.ppm` — macOS: there is no
##     compositor frame to take, so the control is the capture path's own
##     record of REFUSING an owner that does not exist
##     (`plat37_macos_window_capture capture --owner=<absent>`). A capture path
##     that answered OK there would be answering about something other than
##     its target.
##
## `blankControl` says which one a run holds and VALIDATES the refusal: it
## must say `outcome: refused`, attest zero matched windows and claim no G1.
## A refusal record that is missing those, or is not JSON, is not a control,
## and the reader refuses to write a record from it, as it refuses an absent
## frame. When `blank.ppm` exists it wins and nothing here changes how it is
## read.

import std/[json, os]

const
  BlankFrame* = "blank.ppm"
  BlankRefusal* = "blank.capture.json"

type
  BlankControlKind* = enum
    bcMissing       ## neither control is in the run directory
    bcFrame         ## `blank.ppm`: read it like any frame
    bcRefusal       ## a valid absent-owner refusal record
    bcInvalid       ## a refusal record that does not say it refused

  BlankControl* = object
    kind*: BlankControlKind
    path*: string      ## the frame or the record
    detail*: string    ## why a record is invalid
    record*: JsonNode  ## the parsed refusal, for `bcRefusal`

proc blankControl*(runDir: string): BlankControl =
  let frame = runDir / BlankFrame
  if fileExists(frame):
    return BlankControl(kind: bcFrame, path: frame)
  let rec = runDir / BlankRefusal
  if not fileExists(rec):
    return BlankControl(kind: bcMissing, path: frame,
                        detail: "neither " & BlankFrame & " nor " &
                                BlankRefusal & " is in " & runDir)
  var r: JsonNode
  try:
    r = parseFile(rec)
  except CatchableError as e:
    return BlankControl(kind: bcInvalid, path: rec,
                        detail: "not JSON: " & e.msg)
  proc invalid(why: string): BlankControl =
    BlankControl(kind: bcInvalid, path: rec, detail: why)
  if r.kind != JObject:
    return invalid("not a JSON object")
  if r{"outcome"}.getStr("") != "refused":
    return invalid("outcome is '" & r{"outcome"}.getStr("") &
                   "', not 'refused'")
  let att = r{"attestation"}
  if att.isNil or att.kind != JObject or att{"matched"}.isNil or
      att{"matched"}.kind != JInt:
    return invalid("no attestation.matched count")
  if att["matched"].getInt != 0:
    return invalid("attestation.matched is " & $att["matched"].getInt &
                   ", so a window WAS found")
  if r.hasKey("satisfiesG1"):
    return invalid("a refusal claims satisfiesG1")
  BlankControl(kind: bcRefusal, path: rec, record: r)

proc refusalJson*(c: BlankControl): JsonNode =
  ## What a reader records for the blank control on macOS, in place of a
  ## frame reading.
  %*{"control": "absent-owner-refusal", "record": c.path.extractFilename,
     "outcome": c.record["outcome"],
     "matched": c.record["attestation"]["matched"],
     "refusal": c.record{"refusal"}.getStr("")}

proc isRefusalEntry*(entry: JsonNode): bool =
  ## Whether a record's blank entry is the macOS refusal (`refusalJson`)
  ## rather than a frame reading. The suites assert a refusal entry with
  ## `refusalEntryHolds` and a frame reading exactly as before.
  not entry.isNil and entry.kind == JObject and entry.hasKey("control")

proc refusalEntryHolds*(entry: JsonNode): bool =
  ## A refusal entry is a control only when it names the absent-owner
  ## refusal, says `refused` and attests zero windows.
  isRefusalEntry(entry) and
    entry{"control"}.getStr("") == "absent-owner-refusal" and
    entry{"outcome"}.getStr("") == "refused" and
    not entry{"matched"}.isNil and entry["matched"].kind == JInt and
    entry["matched"].getInt == 0
