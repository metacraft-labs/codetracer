## report_cli.nim — `ct report`: make a diagnostic report, look at it, and
## save it to a file.
##
##   ct report create [--recording <folder>] [--environment]
##                    [--component <name> --exit <how it stopped> [--log <file>]]
##   ct report save <id> <file> [--include <part>,…] [--exclude <part>,…]
##   ct report list
##   ct report delete <id>
##
## `create` assembles the report locally and prints its manifest; nothing is
## written anywhere else. `save` is the confirmation: it writes the parts that
## are ticked by default (versions, platform, failure), plus those named by
## `--include` and minus those named by `--exclude`, into a new zip file, and
## prints what it wrote. It never prompts, so a script can run it. Every
## command first removes the reports older than 30 days.
##
## Dispatched by `ct`'s entry point before confutils sees the line, as
## `shell-session` is: the subcommands carry options ct itself does not
## declare.

import std/[options, os, random, strutils, times]
import diagnostic_report

const Usage* = """usage:
  ct report create [--recording <folder>] [--environment]
                   [--component <name> --exit <how it stopped> [--log <file>]]
  ct report save <id> <file> [--include <part>,...] [--exclude <part>,...]
  ct report list
  ct report delete <id>
parts: versions, platform, failure, recording, environment"""

type CliResult* = object
  code*: int
  output*: string   ## for stdout
  errors*: string   ## for stderr

proc usageError(message: string): CliResult =
  CliResult(code: 2, errors: "ct report: " & message & "\n" & Usage & "\n")

proc parseParts(list: string; parts: var set[ReportPart]): string =
  ## Adds the comma-separated part names in `list` to `parts`; returns an
  ## error message, or "".
  for raw in list.split(','):
    let name = raw.strip
    if name.len == 0: continue
    try:
      parts.incl parseEnum[ReportPart](name)
    except ValueError:
      return "unknown part '" & name & "'"
  ""

proc optionValue(args: seq[string]; i: var int; name: string;
                 value: var string): string =
  if i + 1 >= args.len:
    return name & " needs a value"
  inc i
  value = args[i]
  ""

proc createCommand(root: string; args: seq[string]; now: Time;
                   nonce: uint32): CliResult =
  var recording, component, exitText, logPath = ""
  var environment = false
  var i = 0
  while i < args.len:
    var err = ""
    case args[i]
    of "--recording": err = optionValue(args, i, "--recording", recording)
    of "--component": err = optionValue(args, i, "--component", component)
    of "--exit": err = optionValue(args, i, "--exit", exitText)
    of "--log": err = optionValue(args, i, "--log", logPath)
    of "--environment": environment = true
    else: err = "unknown option '" & args[i] & "'"
    if err.len > 0:
      return usageError(err)
    inc i
  if (component.len > 0) != (exitText.len > 0):
    return usageError("--component and --exit go together")
  if logPath.len > 0 and component.len == 0:
    return usageError("--log needs --component and --exit")
  let failure =
    if component.len > 0:
      some(FailureInfo(component: component, exit: exitText, logPath: logPath))
    else:
      none(FailureInfo)
  var env: seq[(string, string)]
  if environment:
    for name, value in envPairs():
      env.add((name, value))
  let manifest = createReport(root, now, nonce, failure, recording, env)
  CliResult(code: 0, output: formatManifest(manifest, DefaultParts) &
    "Nothing has been sent. To save it to a file:\n  ct report save " &
    manifest.id & " <file> [--include recording,environment]\n")

proc saveCommand(root: string; args: seq[string]): CliResult =
  var positional: seq[string]
  var parts = DefaultParts
  var i = 0
  while i < args.len:
    case args[i]
    of "--include", "--exclude":
      var value = ""
      let err = optionValue(args, i, args[i], value)
      if err.len > 0: return usageError(err)
      var named: set[ReportPart]
      let bad = parseParts(value, named)
      if bad.len > 0: return usageError(bad)
      if args[i - 1] == "--include": parts = parts + named
      else: parts = parts - named
    else:
      if args[i].startsWith("--"):
        return usageError("unknown option '" & args[i] & "'")
      positional.add args[i]
    inc i
  if positional.len != 2:
    return usageError("save needs a report id and a file name")
  let manifest = readManifest(root, positional[0])
  let written = saveReport(root, positional[0], positional[1], parts)
  var shown: set[ReportPart]
  for p in written: shown.incl p
  CliResult(code: 0, output: formatManifest(manifest, shown) &
    "Saved to " & positional[1] & "\n")

proc runReportCommand*(root: string; args: seq[string]; now: Time;
                       nonce: uint32): CliResult =
  ## The whole command over `root`, without touching the process's streams:
  ## what `runReportCli` prints, and what the tests read.
  if args.len == 0 or args[0] in ["-h", "--help", "help"]:
    return CliResult(code: (if args.len == 0: 2 else: 0),
                     output: (if args.len == 0: "" else: Usage & "\n"),
                     errors: (if args.len == 0: Usage & "\n" else: ""))
  try:
    discard sweepReports(root, now)
    let rest = args[1 .. ^1]
    case args[0]
    of "create":
      createCommand(root, rest, now, nonce)
    of "save":
      saveCommand(root, rest)
    of "list":
      if rest.len > 0: return usageError("list takes no arguments")
      var output = ""
      for id in reportIds(root):
        output.add id & "\n"
      CliResult(code: 0, output: output)
    of "delete":
      if rest.len != 1: return usageError("delete needs a report id")
      discard readManifest(root, rest[0])
      deleteReport(root, rest[0])
      CliResult(code: 0, output: "Deleted " & rest[0] & "\n")
    else:
      usageError("unknown command '" & args[0] & "'")
  except ReportError as e:
    CliResult(code: 1, errors: "ct report: " & e.msg & "\n")
  except CatchableError as e:
    CliResult(code: 1, errors: "ct report: " & e.msg & "\n")

proc runReportCli*(args: seq[string]): int =
  ## `ct report …` (args without the leading `report`).
  randomize()
  let r = runReportCommand(reportsRoot(), args, getTime(),
                           uint32(rand(0xFFFFFF)))
  if r.output.len > 0: stdout.write(r.output)
  if r.errors.len > 0: stderr.write(r.errors)
  r.code
