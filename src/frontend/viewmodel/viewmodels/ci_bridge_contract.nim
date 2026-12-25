## viewmodels/ci_bridge_contract.nim — CTFEAT-M4.
##
## The pure contract between the CI panel and the hosts that run `ct ci` for
## it: the argv the panel may ask for (and the validator every host applies
## before spawning anything), the whole `ct` command lines the hosts run to
## open a trace, the limits and checks both hosts apply, the result a host
## answers with, and reading `ct ci --json` / `ct import` output.
##
## Every `ct` argument vector the panel's hosts use is built HERE, so that
## `src/tests/cli/ct_ci_bridge_argv_test.nim` can hold each one to `ct`'s own
## command-line description. No ViewModel or reactive dependency,
## so the Desktop main process (`index/ci_bridge.nim`) imports it alone.
## Pure Nim: Native C, JS and WASM.

import std/[json, strutils]

const
  CiLogChunkLimit* = 1000
    ## `ct ci logs --limit` upper bound (chunks, 1..1000).
  CiRunsPageSize* = 50
  CiExitAuthRequired* = 3
    ## `ct ci` exit status for missing/expired credentials (`ci_commands`).
  CiBridgeSubcommands* = ["whoami", "runs", "processes", "traces", "logs",
                          "cancel", "retry"]
    ## The read and action subcommands the panel may run. Producer steps
    ## (`start`, `exec`, `run`, ...), `token` and `download` are not here:
    ## `download` is reached only through the host's trace opener, which picks
    ## the destination itself.
  CiCommandLimitMs* = 120_000
    ## How long a host lets one panel command (`ct ci --json ...`) run.
  CiTransferLimitMs* = 1_800_000
    ## How long a host lets a trace's download, or its import, run.
  CiAnswerLimitMs* = CiCommandLimitMs + 30_000
    ## How long the renderer waits for the main process's answer, which comes
    ## within `CiCommandLimitMs` whatever `ct` does.
  CiOutputLimitBytes* = 64 * 1024 * 1024
    ## The most output a host reads from one command.
  CiNotHttpsText* = "Only https URLs are accepted."
  CiNoAnswerText* = "ct ci did not answer in time"
  CiArgvLogLimit = 300

type
  CiCommandResult* = object
    exitCode*: int
    stdout*: string
    error*: string
      ## A transport failure: `ct` could not be started or answered nothing.
      ## Empty when the command ran (whatever its exit status).

# ---------------------------------------------------------------------------
# argv builders and the validator the Desktop main process re-applies
# ---------------------------------------------------------------------------

proc isCiUuid*(s: string): bool =
  ## A canonical 8-4-4-4-12 hex UUID, as the CI API's ids are.
  if s.len != 36:
    return false
  for i, ch in s:
    if i in [8, 13, 18, 23]:
      if ch != '-':
        return false
    elif ch notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return false
  true

proc orgPrefix(tenantId: string): seq[string] =
  if isCiUuid(tenantId): @["--org=" & tenantId] else: @[]

proc ciWhoamiArgs*(): seq[string] = @["--json", "whoami"]

proc ciRunsArgs*(tenantId = ""): seq[string] =
  @["--json"] & orgPrefix(tenantId) & @["runs", "--page-size=" & $CiRunsPageSize]

proc ciProcessesArgs*(runId: string): seq[string] = @["--json", "processes", runId]
proc ciTracesArgs*(runId: string): seq[string] = @["--json", "traces", runId]
proc ciLogsArgs*(runId: string): seq[string] =
  @["--json", "logs", runId, "--limit=" & $CiLogChunkLimit]
proc ciCancelArgs*(runId: string): seq[string] = @["--json", "cancel", runId]
proc ciRetryArgs*(runId: string): seq[string] = @["--json", "retry", runId]

proc ciArgv*(args: seq[string]): seq[string] =
  ## The `ct` command line of a panel command: `args` are the vector
  ## `validateCiBridgeArgs` accepted.
  @["ci"] & args

proc ciDownloadAddressArgv*(runId, traceId: string): seq[string] =
  ## Asks for a trace's download address; downloads nothing.
  @["ci", "--json", "download", runId, traceId, "--url-only"]

proc ciDownloadArgv*(runId, traceId, bundle: string): seq[string] =
  ## Downloads a trace to `bundle`, replacing a file that is there.
  @["ci", "--json", "download", runId, traceId, "--output=" & bundle]

proc ciImportArgv*(bundle, folder: string): seq[string] =
  ## Unpacks `bundle` into `folder` (emptied first) and records it.
  @["import", bundle, folder]

proc ciTraceScratchName*(traceId: string; pid, serial: int): string =
  ## The name one opening of a trace gives its bundle and folder. No two
  ## openings share one, whether in this process or in another.
  traceId & "-" & $pid & "-" & $serial

proc ciLoggableArgv*(args: seq[string]): string =
  ## An argument vector nobody checked, for a log: every argument quoted and
  ## escaped, on one line, of bounded length.
  for a in args:
    if result.len > 0:
      result.add ' '
    result.add escape(a)
    if result.len > CiArgvLogLimit:
      return result[0 ..< CiArgvLogLimit] & "..."

proc ciTooSlowText*(limitMs: int): string =
  "ct did not finish within " & $(limitMs div 1000) & " s and was stopped"

proc boundedIntFlag(arg, name: string; lo, hi: int): bool =
  let prefix = "--" & name & "="
  if not arg.startsWith(prefix):
    return false
  let digits = arg[prefix.len .. ^1]
  if digits.len == 0 or digits.len > 4 or not digits.allCharsInSet({'0'..'9'}):
    return false
  let v = parseInt(digits)
  v >= lo and v <= hi

proc validateCiBridgeArgs*(args: seq[string]): tuple[ok: bool, reason: string] =
  ## True only for an argv the panel builds: `--json`, an optional
  ## `--org=<uuid>`, one of `CiBridgeSubcommands`, and that subcommand's exact
  ## operands (run ids must be UUIDs; the only flags are bounded integers).
  ## Anything else — another subcommand, a path, a URL, `--token`,
  ## `--base-url`, an option smuggled as a run id — is refused, so a renderer
  ## cannot make the main process run an arbitrary `ct` command.
  if args.len < 2 or args[0] != "--json":
    return (false, "the first argument must be --json")
  var i = 1
  if args[i].startsWith("--org="):
    if not isCiUuid(args[i]["--org=".len .. ^1]):
      return (false, "--org must name a tenant UUID")
    inc i
  if i >= args.len:
    return (false, "no subcommand")
  let sub = args[i]
  if sub notin CiBridgeSubcommands:
    return (false, "subcommand " & ciLoggableArgv(@[sub]) &
      " is not available to the CI panel")
  let rest = args[i + 1 .. ^1]
  case sub
  of "whoami":
    if rest.len != 0:
      return (false, "whoami takes no operands")
  of "runs":
    if rest.len > 1 or (rest.len == 1 and not boundedIntFlag(rest[0], "page-size", 1, 200)):
      return (false, "runs takes only --page-size=<1..200>")
  of "processes", "traces", "cancel", "retry":
    if rest.len != 1 or not isCiUuid(rest[0]):
      return (false, sub & " takes exactly one run UUID")
  of "logs":
    if rest.len < 1 or rest.len > 2 or not isCiUuid(rest[0]):
      return (false, "logs takes one run UUID")
    if rest.len == 2 and not boundedIntFlag(rest[1], "limit", 1, CiLogChunkLimit):
      return (false, "logs takes only --limit=<1..1000>")
  else:
    return (false, "unsupported subcommand")
  (true, "")

proc validateCiTraceRef*(runId, traceId: string): bool =
  ## The trace opener's inputs: both CI ids, nothing else.
  isCiUuid(runId) and isCiUuid(traceId)

proc ciPrivateDirRefusal*(path: string; isLink, isDir, ours: bool;
                          mode: int): string =
  ## Why a host must not keep a CI trace or a command's output in `path`, or
  ## "". The host makes the directory and then asks the file system what is
  ## there WITHOUT following a link: making a directory succeeds when one
  ## already exists, whoever made it.
  let what =
    if isLink: "it is a symbolic link"
    elif not isDir: "it is not a directory"
    elif not ours: "it belongs to another user"
    elif (mode and 0o077) != 0: "other users have access to it"
    else: return ""
  "The folder " & path & " is not private: " & what &
    ". Remove it and try again."

# ---------------------------------------------------------------------------
# Reading `ct ci --json` output
# ---------------------------------------------------------------------------

proc parseCiJson*(stdout: string): JsonNode =
  ## The JSON document `ct ci --json` printed, or nil. Narration a command
  ## may print before its JSON (none does today) is skipped up to the first
  ## line that opens an object or array.
  let text = stdout.strip()
  if text.len == 0:
    return nil
  var start = -1
  var lineStart = 0
  for idx in 0 .. text.len:
    if idx == text.len or text[idx] == '\n':
      if lineStart < text.len and text[lineStart] in {'{', '['}:
        start = lineStart
        break
      lineStart = idx + 1
  if start < 0:
    return nil
  try:
    parseJson(text[start .. ^1])
  except:
    # Bare `except:`: on the JS backend `parseJson` throws the engine's own
    # `SyntaxError`, which no Nim exception type matches, so truncated output
    # would escape as an exception instead of answering nil.
    nil

proc firstLine(s: string): string =
  for line in s.splitLines():
    if line.strip().len > 0:
      return line.strip()
  ""

proc failureMessage*(res: CiCommandResult; j: JsonNode; what: string): string =
  ## A one-line, human-readable reason for a failed `ct ci` call.
  if res.error.len > 0:
    return "Could not run ct ci " & what & ": " & res.error
  if not j.isNil and j.kind == JObject:
    let msg = j{"message"}.getStr("")
    if msg.len > 0:
      return msg
  let line = firstLine(res.stdout)
  if line.len > 0:
    return line
  "ct ci " & what & " failed (exit " & $res.exitCode & ")"

proc isUnauthenticated*(res: CiCommandResult; j: JsonNode): bool =
  if res.exitCode == CiExitAuthRequired:
    return true
  not j.isNil and j.kind == JObject and
    (j{"error"}.getStr("") == "unauthenticated" or
     (j.hasKey("authenticated") and not j{"authenticated"}.getBool(true)))

proc ciNotDeletedText*(path, why: string): string =
  "could not delete " & path & ": " & why

proc ciDownloadIsHttps*(answer: JsonNode): bool =
  ## Reads `downloadUrl` of a `ct ci --json download` answer. Only https URLs
  ## are accepted.
  const scheme = "https://"
  let address = answer{"downloadUrl"}.getStr("")
  address.len > scheme.len and
    address[0 ..< scheme.len].toLowerAscii() == scheme

proc recordingIdOfImport*(output: string): string =
  ## `ct import` prints `recorded with id <id>`; the id, or "".
  for line in output.splitLines():
    let t = line.strip()
    const marker = "recorded with id "
    if t.startsWith(marker):
      return t[marker.len .. ^1].strip()
  ""
