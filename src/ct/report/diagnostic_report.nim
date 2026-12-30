## diagnostic_report.nim — the local diagnostic report.
##
## A report is a directory, `reports/<id>/` in the per-user state directory
## (`$CODETRACER_HOME/state/reports`, else `$XDG_STATE_HOME/codetracer/
## reports`), that holds one file per part:
##
## ==============  ========  =================================================
## Part            Default   File and content
## ==============  ========  =================================================
## versions        included  `versions.json`: CodeTracer's version and commit
## platform        included  `platform.json`: OS, its version, the CPU and the
##                           display server — no host name, no user name
## failure         included  `failure.json`: the failing component, its exit
##                           status or signal, and the last 200 lines of its
##                           log after `log_scrubber`
## recording       on request  `recording.path`: the recording's folder, copied
##                           into the saved file only when included
## environment     on request  `environment.txt`: the environment variables
## ==============  ========  =================================================
##
## and `manifest.json`, which lists every part with its file, size and one-line
## description, the report's id and its creation time.
##
## Nothing here sends anything anywhere. `saveReport` writes the parts the
## caller selected into one zip file the user names, and is called only after
## the user has seen the manifest and confirmed (`ct report save`, or the
## desktop's confirm dialog). A report is kept for `ReportRetention` after it
## was created; `sweepReports` removes older ones, and every `ct report`
## command runs it first.

import std/[algorithm, json, options, os, osproc, sequtils, strutils, times]
import ../../common/[ct_home, log_scrubber]
import ../utilities/zip
import ../version

const
  ReportRetention* = initDuration(days = 30)
  FailureLogLines* = 200
  ManifestFile* = "manifest.json"
  ReportsDirName = "reports"

type
  ReportPart* = enum
    rpVersions = "versions"
    rpPlatform = "platform"
    rpFailure = "failure"
    rpRecording = "recording"
    rpEnvironment = "environment"

  ManifestEntry* = object
    part*: ReportPart
    file*: string        ## relative to the report's directory
    size*: int64         ## bytes; a recording's is its folder's total
    description*: string
    byDefault*: bool     ## included unless the user unticks it

  Manifest* = object
    id*: string
    created*: Time
    entries*: seq[ManifestEntry]

  FailureInfo* = object
    component*: string   ## e.g. "replay-server"
    exit*: string        ## e.g. "exit code 101", "signal 11 (SIGSEGV)"
    logPath*: string     ## the component's log; "" when there is none

  ReportError* = object of CatchableError

const DefaultParts* = {rpVersions, rpPlatform, rpFailure}

proc reportsRoot*(): string =
  ctStateDir() / ReportsDirName

proc reportDir*(root, id: string): string =
  root / id

proc validReportId*(id: string): bool =
  ## Ids are made here: `yyyyMMdd-HHmmss-<6 hex>`. Anything else (a path, `..`)
  ## is refused before it is joined to a directory.
  id.len == 22 and id[8] == '-' and id[15] == '-' and
    id[0 .. 7].allIt(it in Digits) and id[9 .. 14].allIt(it in Digits) and
    id[16 .. 21].allIt(it in HexDigits)

proc newReportId*(now: Time; nonce: uint32): string =
  now.utc.format("yyyyMMdd-HHmmss") & "-" & toHex(nonce and 0xFFFFFF'u32, 6).toLowerAscii

proc partDescription(part: ReportPart): string =
  case part
  of rpVersions: "CodeTracer's version"
  of rpPlatform: "operating system, its version, CPU and display server"
  of rpFailure: "the failing component, how it stopped, and the last " &
    $FailureLogLines & " lines of its log, scrubbed"
  of rpRecording: "the recording the session had open; it holds your " &
    "program's data"
  of rpEnvironment: "the environment variables; they can hold secrets"

proc osVersion(): string =
  when defined(linux):
    for line in lines("/etc/os-release"):
      if line.startsWith("PRETTY_NAME="):
        return line["PRETTY_NAME=".len .. ^1].strip(chars = {'"'})
    ""
  elif defined(macosx):
    try: execProcess("sw_vers", args = ["-productVersion"],
                     options = {poUsePath}).strip
    except CatchableError: ""
  else:
    ""

proc displayServer*(env: proc (name: string): string): string =
  if env("WAYLAND_DISPLAY").len > 0: "wayland"
  elif env("DISPLAY").len > 0: "x11"
  elif defined(macosx): "quartz"
  elif defined(windows): "windows"
  else: "none"

proc platformJson*(): JsonNode =
  var os = ""
  try: os = osVersion()
  except CatchableError: discard
  %*{
    "os": hostOS,
    "osVersion": os,
    "cpu": hostCPU,
    "displayServer": displayServer(proc (n: string): string = getEnv(n)),
  }

proc versionsJson*(): JsonNode =
  %*{"codetracer": CodeTracerVersionStr}

proc tailLines*(path: string; count: int): seq[string] =
  if path.len == 0 or not fileExists(path):
    return @[]
  let all = readFile(path).splitLines
  var lines = all
  if lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  lines[max(0, lines.len - count) .. ^1]

proc failureJson*(failure: FailureInfo): JsonNode =
  let tail = tailLines(failure.logPath, FailureLogLines)
  %*{
    "component": failure.component,
    "exit": failure.exit,
    "logTail": scrubText(tail.join("\n")).splitLines,
  }

proc folderSize(path: string): int64 =
  for file in walkDirRec(path):
    try: result += getFileSize(file)
    except OSError: discard

proc writeManifest(dir: string; manifest: Manifest) =
  var entries = newJArray()
  for e in manifest.entries:
    entries.add %*{"part": $e.part, "file": e.file, "size": e.size,
                   "description": e.description, "byDefault": e.byDefault}
  # config-write-boundary: not a config file (a diagnostic report: CodeTracer-owned state under state/reports, never a user-managed file)
  writeFile(dir / ManifestFile, $(%*{
    "id": manifest.id,
    "created": manifest.created.utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'"),
    "parts": entries,
  }))

proc readManifest*(root, id: string): Manifest =
  if not validReportId(id):
    raise newException(ReportError, "not a report id: '" & id & "'")
  let path = reportDir(root, id) / ManifestFile
  if not fileExists(path):
    raise newException(ReportError, "no report '" & id & "'")
  let node = parseFile(path)
  result.id = node["id"].getStr
  result.created = parseTime(node["created"].getStr,
                             "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
  for e in node["parts"]:
    result.entries.add ManifestEntry(
      part: parseEnum[ReportPart](e["part"].getStr),
      file: e["file"].getStr, size: e["size"].getBiggestInt,
      description: e["description"].getStr, byDefault: e["byDefault"].getBool)

proc addPart(dir: string; manifest: var Manifest; part: ReportPart;
             file, content: string) =
  # config-write-boundary: not a config file (a diagnostic report: CodeTracer-owned state under state/reports, never a user-managed file)
  writeFile(dir / file, content)
  manifest.entries.add ManifestEntry(part: part, file: file,
    size: getFileSize(dir / file), description: partDescription(part),
    byDefault: part in DefaultParts)

proc createReport*(root: string; now: Time; nonce: uint32;
                   failure = none(FailureInfo); recording = "";
                   environment: openArray[(string, string)] = []): Manifest =
  ## Assembles a report under `root` and returns its manifest. Recording and
  ## environment are listed only when given, and are never included by
  ## default.
  result.id = newReportId(now, nonce)
  result.created = fromUnix(now.toUnix)
  let dir = reportDir(root, result.id)
  if dirExists(dir):
    raise newException(ReportError, "report '" & result.id & "' exists")
  createDir(dir)
  addPart(dir, result, rpVersions, "versions.json", $versionsJson())
  addPart(dir, result, rpPlatform, "platform.json", $platformJson())
  if failure.isSome:
    addPart(dir, result, rpFailure, "failure.json", $failureJson(failure.get))
  if recording.len > 0:
    let folder = absolutePath(recording)
    if not dirExists(folder):
      raise newException(ReportError, "no recording at '" & recording & "'")
    # config-write-boundary: not a config file (a diagnostic report: CodeTracer-owned state under state/reports, never a user-managed file)
    writeFile(dir / "recording.path", folder)
    result.entries.add ManifestEntry(part: rpRecording, file: "recording.path",
      size: folderSize(folder), description: partDescription(rpRecording),
      byDefault: false)
  if environment.len > 0:
    let text = environment.toSeq.sortedByIt(it[0]).mapIt(it[0] & "=" & it[1]).join("\n") & "\n"
    addPart(dir, result, rpEnvironment, "environment.txt", text)
    when defined(posix):
      setFilePermissions(dir / "environment.txt", {fpUserRead, fpUserWrite})
  writeManifest(dir, result)

proc formatManifest*(manifest: Manifest; included: set[ReportPart]): string =
  ## The lines `ct report` prints and the desktop's dialog shows: one per
  ## part, ticked or not, with its size and description.
  result = "Report " & manifest.id & ", created " &
    manifest.created.utc.format("yyyy-MM-dd HH:mm:ss") & " UTC\n"
  for e in manifest.entries:
    let mark = if e.part in included: "[x]" else: "[ ]"
    result.add "  " & mark & " " & alignLeft($e.part, 12) &
      align(formatSize(e.size, includeSpace = true), 10) & "  " &
      e.description & "\n"

proc saveReport*(root, id, destination: string;
                 included: set[ReportPart]): seq[ReportPart] =
  ## Writes the parts in `included` that the report has, and a manifest that
  ## lists exactly those, into the zip file `destination`, which must not
  ## exist. Returns the parts written.
  let manifest = readManifest(root, id)
  if fileExists(destination) or dirExists(destination):
    raise newException(ReportError, "'" & destination & "' exists; choose another name")
  let dir = reportDir(root, id)
  let staging = dir & ".saving"
  removeDir(staging)
  createDir(staging)
  try:
    var written = Manifest(id: manifest.id, created: manifest.created)
    for e in manifest.entries:
      if e.part notin included:
        continue
      if e.part == rpRecording:
        let folder = readFile(dir / e.file).strip
        if not dirExists(folder):
          raise newException(ReportError, "the recording at '" & folder &
            "' is gone")
        copyDir(folder, staging / "recording")
        written.entries.add ManifestEntry(part: rpRecording, file: "recording",
          size: e.size, description: e.description, byDefault: false)
      else:
        # config-write-boundary: not a config file (a diagnostic report: CodeTracer-owned state under state/reports, never a user-managed file)
        copyFile(dir / e.file, staging / e.file)
        written.entries.add e
      result.add e.part
    writeManifest(staging, written)
    zipFolder(staging, destination)
  finally:
    removeDir(staging)

proc reportIds*(root: string): seq[string] =
  if not dirExists(root):
    return
  for kind, path in walkDir(root):
    let name = path.extractFilename
    if kind == pcDir and validReportId(name):
      result.add name
  result.sort()

proc deleteReport*(root, id: string) =
  if not validReportId(id):
    raise newException(ReportError, "not a report id: '" & id & "'")
  removeDir(reportDir(root, id))

proc sweepReports*(root: string; now: Time;
                   retention = ReportRetention): seq[string] =
  ## Removes the reports created more than `retention` before `now` and
  ## returns their ids. A report whose manifest cannot be read is judged by
  ## the creation time its id carries.
  for id in reportIds(root):
    var created: Time
    try:
      created = readManifest(root, id).created
    except CatchableError:
      try:
        created = parseTime(id[0 .. 14], "yyyyMMdd-HHmmss", utc())
      except CatchableError:
        continue
    if now - created > retention:
      deleteReport(root, id)
      result.add id
