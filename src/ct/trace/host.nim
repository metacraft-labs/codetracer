import
  std / [ options, strformat, strutils, osproc, os, json, uri, sets, strtabs, sequtils ],
  ../../common/[ types, trace_index, paths, lang ],
  storage_and_import,
  session_import,
  ctfs_sources,
  source_paths,
  trace_container,
  trace_kind,
  ../utilities/[ language_detection, bounded_http ],
  ../online_sharing/mcr_enrichment,
  storage_fetch


# hosts a codetracer server that can be accessed in the browser
# codetracer host --port <port>
#        [--backend-socket-port <port>]
#        [--frontend-socket <port>]
#        [--frontend-socket-parameters <parameters>]
#        [--trace-path <path-to-.ct-file-or-trace-folder>]
#        <trace-id>/<trace-folder>

const
  DEFAULT_SOCKET_PORT: int = 5_000
  DEFAULT_IDLE_TIMEOUT_MS = 10 * 60 * 1_000
  IDLE_TIMEOUT_DISABLED = -1
  LOCAL_STORAGE_PROTOCOL = "local-storage"
  REPLAY_PROBLEM_MARKER = "CODETRACER_REPLAY_PROBLEM"

type
  IdleTimeoutResult* = object
    ok*: bool
    value*: int
    error*: string

  HostStartCoordinates* = object
    traceId*: string
    spanId*: string
    geid*: string
    wallTimeUnixNs*: string
    monotonicTimeNs*: string
    materializedArtifactKey*: string
    materializedMomentId*: string
    # The key of the recording-manifest slice that holds the position
    # (`replay_start.slice_key`), which `ct host` imports: such slices carry no
    # geid range to select by. Empty when the start names no slice.
    sliceKey*: string

  HostResolvedTrace* = object
    # M-REC-3: UUIDv7 recording-id string.  Pre-M-REC-2 this was the
    # integer trace-counter id; M-REC-2 flipped the type and M-REC-3
    # renamed the field from ``traceId`` to ``recordingId`` so the
    # codebase speaks "recording" rather than the overloaded "trace_id".
    recordingId*: string
    start*: HostStartCoordinates

  StorageProtocolOptions* = object
    baseUrl*: string
    tenantId*: string
    token*: string
    protocol*: string

proc okResult(value: int): IdleTimeoutResult =
  IdleTimeoutResult(ok: true, value: value, error: "")

proc errResult(message: string): IdleTimeoutResult =
  IdleTimeoutResult(ok: false, value: 0, error: message)

proc isStorageFailureMessage(message: string): bool =
  ## Keep this classifier aligned with the local-storage CTFS read errors below.
  ## ReplayAgent treats REPLAY_PROBLEM_MARKER as the stable bridge contract; this
  ## text classifier is a narrow fallback until ct host carries typed failures.
  let lower = message.toLowerAscii()
  lower.contains("storage read failed") or
    lower.contains("storage protocol error") or
    lower.contains("no readable ctfs shard replica") or
    (lower.contains("failed to load local manifest") and
      lower.contains("/trace-storage")) or
    (lower.contains("no such file or directory") and
      lower.contains("/trace-storage"))

proc replayProblemJson(code, title, detail: string): string =
  $(%*{
    "type": "about:blank",
    "title": title,
    "status": 424,
    "detail": detail,
    "code": code
  })

proc emitReplayProblemForHostFailure(message: string) =
  if isStorageFailureMessage(message):
    echo REPLAY_PROBLEM_MARKER, " ", replayProblemJson(
      "storage_failure",
      "Storage failure",
      "Replay storage objects could not be read from any available replica.")
    flushFile(stdout)

template importOrQuit(importedPath: string; body: untyped): untyped =
  ## ``body`` — importing ``importedPath``, the ``--trace-path`` the user
  ## passed — with any failure it raises turned into one ``ct host: error:
  ## cannot import <importedPath>: <reason>`` line and exit 1, the way the
  ## neighbouring import failures end. Usable as an expression: ``body``'s
  ## value is the result.
  ##
  ## The reason is printed verbatim because the readers name the field they
  ## refuse on (``ctfs-container.md``: "A reader must name the field it is
  ## refusing on"), e.g. *"CTFS container version 3 is not readable: this
  ## reader reads versions 5 and 6. Re-record the trace"* from ``openCtfs``
  ## (raised by ``materializeCtfsSources``), or *"meta.dat: version 6 is not
  ## readable: …"* from ``readCtfsMetaDat`` (raised by ``importTrace``);
  ## ``src/tests/gui/tests/cross-platform-replay.spec.ts`` matches the first.
  ## Either one raising uncaught gave the user a Nim stack trace instead of
  ## the reason (codetracer-pm issue
  ## ``2026-10-04-ct-importer-turns-a-container-refusal-into-false.md``).
  ##
  ## It wraps the ``--trace-path`` imports in ``hostCommand`` rather than the
  ## steps inside ``importCtFile`` / ``importTraceFolder``, because those two
  ## are also reached from a manifest (``importLocalManifest``), whose own
  ## handler already reports a failure as ``failed to load local manifest:
  ## <reason>`` and must keep doing so; and there the path being imported is
  ## a resolved or downloaded file, not one the user passed.
  try:
    body
  except CatchableError as e:
    emitReplayProblemForHostFailure(e.msg)
    echo "ct host: error: cannot import ", importedPath, ": ", e.msg
    quit(1)

const DefaultHostBind* = "127.0.0.1"
  ## LOOPBACK, because `CLI/ct/host.md` says so and gives the reason: "a trace
  ## contains the recorded program's memory and I/O". Serving that on a
  ## routable interface has to be something the operator asked for.

proc resolveHostBind*(flagValue, envValue: string): string =
  ## The interface `ct host` tells the Electron main process to bind.
  ##
  ## `--bind` wins over `CODETRACER_HOST_BIND`, which wins over loopback —
  ## the precedence `--idle-timeout` / `CODETRACER_HOST_IDLE_TIMEOUT` already
  ## uses a few lines below, and the one that lets a shell profile widen the
  ## default without taking the flag away from a single invocation.
  ##
  ## The flag's own default is the EMPTY string rather than `127.0.0.1`, which
  ## is what makes this function possible at all: with `127.0.0.1` as the
  ## declared default there is no value that means "the operator said nothing",
  ## so the environment variable could never be consulted without also
  ## overriding an explicit `--bind 127.0.0.1`.
  ##
  ## Whitespace-only is treated as absent. A malformed address is NOT rejected
  ## here — the bind failure names the address and the errno, and duplicating
  ## the platform's own address parsing would only disagree with it.
  let flag = flagValue.strip()
  if flag.len > 0:
    return flag
  let env = envValue.strip()
  if env.len > 0:
    return env
  DefaultHostBind

type HostPortResolution* = object
  ## What `resolveHostPort` decided, and whether the caller must read the port
  ## back from the listening socket.
  port*: int
    ## `0` means "let the kernel choose", which is what `listen(0)` does.
  autoAssigned*: bool
    ## True when nobody named a port. The URL is then NOT derivable before the
    ## listen, which is the whole reason this field exists: §High-Level Rules
    ## requires the URL on stdout "in a form a supervising process can parse
    ## before the first client connects", and a supervisor cannot parse a port
    ## nobody printed.
  error*: string
    ## Non-empty when the environment named something that is not a port. An
    ## unparseable `CODETRACER_HOST_PORT` is REFUSED rather than ignored: a
    ## typo that silently fell back to auto-assign would put the server on a
    ## port the operator did not choose and did not know about.

const AutoAssignPort* = 0
  ## What goes to `listen()` when nobody named a port. `0` is the kernel's own
  ## spelling for "any free port", so there is no scan and no race between
  ## choosing and binding.

proc resolveHostPort*(flagValue: int; envValue: string): HostPortResolution =
  ## The port `ct host` tells the Electron main process to listen on.
  ##
  ## `--port` wins over `CODETRACER_HOST_PORT`, which wins over auto-assign —
  ## the precedence `--bind` / `CODETRACER_HOST_BIND` and `--idle-timeout` /
  ## `CODETRACER_HOST_IDLE_TIMEOUT` already use, and the one that lets a shell
  ## profile or a container's environment supply a port without taking the flag
  ## away from a single invocation.
  ##
  ## The flag's own default is `-1` rather than a port number, which is what
  ## makes this function possible: with a real default there is no value that
  ## means "the operator said nothing".
  ##
  ## **A negative flag value is an error and auto-assign is not.** `--port -1`
  ## is what absence looks like, so it cannot also be a refusal; any OTHER
  ## negative number is a caller mistake and is rejected by `hostCommand`,
  ## which is where that check already lived.
  if flagValue >= 0:
    # `--port 0` is auto-assign SAID OUT LOUD, not a chosen port. Port 0 is not
    # connectable, so a caller told to wait for a URL naming it would wait for
    # something no client can reach — and `listen(0)` is exactly what
    # auto-assign does, so the two are the same request spelled two ways.
    return HostPortResolution(port: flagValue, autoAssigned: flagValue == 0)
  let env = envValue.strip()
  if env.len > 0:
    var parsed = 0
    try:
      parsed = parseInt(env)
    except ValueError:
      return HostPortResolution(error:
        "CODETRACER_HOST_PORT is set to '" & env & "', which is not a port")
    if parsed < 0 or parsed > 65535:
      return HostPortResolution(error:
        "CODETRACER_HOST_PORT is set to '" & env &
        "', which is outside 0-65535")
    # A deliberate `CODETRACER_HOST_PORT=0` is auto-assign, said explicitly.
    # Treating it as a chosen port would make the caller wait for a URL naming
    # port 0, which no client can connect to.
    return HostPortResolution(port: parsed, autoAssigned: parsed == 0)
  HostPortResolution(port: AutoAssignPort, autoAssigned: true)

proc parseIdleTimeoutMs*(raw: string): IdleTimeoutResult =
  ## Parse a human-friendly duration string into milliseconds.
  ## Supports suffixes: ms, s, m, h. Empty => default. 0/never/off => disabled.
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return okResult(DEFAULT_IDLE_TIMEOUT_MS)

  let lower = trimmed.toLowerAscii()
  if lower in ["never", "off"]:
    return okResult(IDLE_TIMEOUT_DISABLED)

  var multiplier = 1_000
  var numberPart = lower
  if lower.endsWith("ms"):
    numberPart = lower[0 .. ^3]
    multiplier = 1
  elif lower.endsWith("s"):
    numberPart = lower[0 .. ^2]
    multiplier = 1_000
  elif lower.endsWith("m"):
    numberPart = lower[0 .. ^2]
    multiplier = 60_000
  elif lower.endsWith("h"):
    numberPart = lower[0 .. ^2]
    multiplier = 60 * 60 * 1_000

  var base = 0
  try:
    base = parseInt(numberPart)
  except CatchableError:
    return errResult(fmt"invalid idle timeout value: {raw}")

  if base < 0:
    return errResult(fmt"idle timeout must be non-negative: {raw}")
  if base == 0:
    return okResult(IDLE_TIMEOUT_DISABLED)

  return okResult(base * multiplier)

proc copyDirContents(srcDir, destDir: string) =
  ## Recursively copy all contents of srcDir into destDir.
  ## Creates destDir if it does not exist.
  createDir(destDir)
  for entry in walkDir(srcDir):
    let destPath = destDir / entry.path.extractFilename
    case entry.kind
    of pcFile, pcLinkToFile:
      copyFile(entry.path, destPath)
    of pcDir, pcLinkToDir:
      copyDirContents(entry.path, destPath)

proc normalizedForCompare(path: string): string =
  path.replace('\\', '/').strip(leading = false, trailing = true, chars = {'/'})

proc pathInside(path, root: string): bool =
  let normalizedPath = normalizedForCompare(path)
  let normalizedRoot = normalizedForCompare(root)
  normalizedPath == normalizedRoot or normalizedPath.startsWith(normalizedRoot & "/")

proc dropFilesPrefix(path: string): string =
  let normalized = path.replace('\\', '/')
  if normalized.startsWith("files/"):
    normalized["files/".len .. ^1]
  else:
    normalized

proc safeFileExists(path: string): bool =
  try:
    fileExists(path)
  except OSError:
    false

proc materializeImportedTracePath(tempDir, sourcePath, payloadPath: string): bool =
  if payloadPath.len == 0 or payloadPath.startsWith(".."):
    return false

  let targetPath = tempDir / "files" / payloadPath
  let payloadFileName = sourcePath.extractFilename
  let effectiveSourcePath =
    if safeFileExists(sourcePath):
      sourcePath
    elif payloadFileName in MATERIALIZED_TRACE_EVENT_FILES and
        safeFileExists(tempDir / payloadFileName):
      tempDir / payloadFileName
    else:
      sourcePath

  if safeFileExists(effectiveSourcePath) and
      normalizedForCompare(effectiveSourcePath) != normalizedForCompare(targetPath):
    try:
      createDir(targetPath.parentDir)
      copyFile(effectiveSourcePath, targetPath)
    except CatchableError as e:
      echo fmt"WARNING: trying to copy trace path {effectiveSourcePath} error: ", e.msg
      echo "  skipping copying that file"

  safeFileExists(targetPath)

proc normalizeImportedTracePaths(tempDir: string) =
  ## Local manifest imports copy companion files into a transient trace folder.
  ## Make `paths.json` point at the self-contained files/ payload so the
  ## imported trace remains browsable after the manifest temp directory is
  ## gone.  M-REC-1.5: the canonical CTFS-internal name is `paths.json`; the
  ## legacy `runtime_tracing` materialized layout (Python/Ruby/JS recorders)
  ## still ships a `trace_paths.json` sidecar.  We accept whichever is
  ## present as the input and rewrite BOTH names so the frontend (reads
  ## `paths.json`) and consumers of the legacy sidecar see the same
  ## self-contained relative paths.
  let canonicalPathsPath = tempDir / "paths.json"
  let legacyPathsPath = tempDir / "trace_paths.json"
  let runtimePathsPath =
    if fileExists(canonicalPathsPath): canonicalPathsPath
    elif fileExists(legacyPathsPath): legacyPathsPath
    else: canonicalPathsPath
  if not fileExists(runtimePathsPath):
    writeFile(canonicalPathsPath, "[]")
    return

  var rawPaths: seq[string] = @[]
  try:
    let runtimePathsJson = parseJson(readFile(runtimePathsPath))
    if runtimePathsJson.kind == JArray:
      for pathNode in runtimePathsJson:
        if pathNode.kind == JString:
          rawPaths.add(pathNode.getStr())
  except CatchableError as e:
    echo "WARNING: failed to parse paths.json for local import: ", e.msg
    return

  var normalizedPaths: seq[string] = @[]
  for rawPath in rawPaths:
    if rawPath.len == 0:
      continue

    let rawFileName = rawPath.replace('\\', '/').extractFilename
    if rawFileName in MATERIALIZED_TRACE_EVENT_FILES and safeFileExists(tempDir / rawFileName):
      normalizedPaths.add(rawFileName)
      continue

    var sourcePath = rawPath
    var payloadPath = rawPath
    if isAbsoluteTracePath(rawPath):
      if pathInside(rawPath, tempDir):
        payloadPath = dropFilesPrefix(relativePath(rawPath, tempDir))
      else:
        payloadPath = tracePayloadRelativePath(rawPath, "")
    else:
      sourcePath = tempDir / rawPath
      payloadPath = dropFilesPrefix(rawPath)

    if materializeImportedTracePath(tempDir, sourcePath, payloadPath):
      normalizedPaths.add(payloadPath.replace('\\', '/'))
    else:
      normalizedPaths.add(rawPath)

  # Write the normalized, self-contained path list under the canonical
  # name. Also refresh the legacy `trace_paths.json` sidecar when the
  # imported folder shipped one, so tooling that still reads the old
  # name sees the same relative payload paths.
  let normalizedJson = $(%normalizedPaths)
  writeFile(canonicalPathsPath, normalizedJson)
  if fileExists(legacyPathsPath):
    writeFile(legacyPathsPath, normalizedJson)

proc importCtFile(ctFilePath: string): string =
  ## M-REC-2: returns the UUIDv7 recording-id assigned by importTrace.
  ## Import a standalone .ct file by creating a minimal trace folder
  ## around it and importing into the database.
  ##
  ## Copies the entire parent directory contents (not just the .ct file)
  ## so that companion files such as `binaries/` and source files are
  ## preserved. After copying, MCR trace enrichment is attempted via
  ## `ct-mcr export --portable` (best-effort — skipped when ct-mcr is
  ## not available).
  ##
  ## Returns the assigned trace ID.
  # A new private folder for this import alone, removed once the import has
  # copied what it keeps (`importTrace` copies into the recording's own
  # folder), also when it raises.
  let tempDir = newPrivateTempDir("ct-host-")
  defer:
    try: removeDir(tempDir) except CatchableError: discard

  # Copy the entire source directory into the temp folder so that
  # companion artifacts (binaries/, source files, etc.) are available
  # for enrichment and import.
  let sourceDir = ctFilePath.parentDir
  copyDirContents(sourceDir, tempDir)

  # Ensure the .ct file is named trace.ct for the import machinery.
  let ctFileName = ctFilePath.extractFilename
  if ctFileName != "trace.ct":
    let copiedCtPath = tempDir / ctFileName
    if fileExists(copiedCtPath):
      moveFile(copiedCtPath, tempDir / "trace.ct")

  # Attempt MCR trace enrichment (adds binaries and debug symbols to the
  # .ct container). This is best-effort: if ct-mcr is not found or the
  # file is not an MCR trace, we continue without enrichment.
  let enriched = enrichMcrTraceIfNeeded(tempDir)
  if enriched:
    echo "ct host: MCR trace enriched with portable binaries/symbols"

  # M-REC-1.5: importTrace now reads metadata from the CTFS `meta.dat`
  # directly — no more legacy JSON sidecar bridge files.
  # A container the reader refuses raises here with the reader's reason;
  # the caller reports it (`importOrQuit` for `--trace-path`, the manifest
  # handler for a manifest).
  let ctfsSourcesExtracted =
    materializeCtfsSources(tempDir / "trace.ct", tempDir)
  if ctfsSourcesExtracted:
    echo "ct host: extracted CTFS source metadata"

  if not fileExists(tempDir / "paths.json"):
    writeFile(tempDir / "paths.json", "[]")

  normalizeImportedTracePaths(tempDir)

  # Copy source files into files/ subdirectory if not already present.
  # This mirrors the layout expected by the frontend for source display.
  if not dirExists(tempDir / "files"):
    for entry in walkDir(tempDir):
      if entry.kind == pcFile:
        let ext = entry.path.splitFile.ext.toLowerAscii
        if ext in [".c", ".cpp", ".h", ".hpp", ".rs", ".py", ".rb", ".nim", ".js", ".ts"]:
          let filesDir = tempDir / "files" / sourceDir.strip(chars = {'/'})
          createDir(filesDir)
          copyFile(entry.path, filesDir / entry.path.extractFilename)

  # `importTrace` reads `meta.dat` itself, so a container that opened above
  # can still be refused here (a `meta.dat` version this reader does not
  # read, or none at all); that raises to the caller, as above.
  let trace = importTrace(
    tempDir,
    NO_RECORDING_ID,
    NO_PID,
    LangUnknown,
    traceKind = "rr")
  if trace.isNil:
    echo "ct host: error: failed to import trace from ", ctFilePath
    quit(1)

  let importedCtPath = $trace.outputFolder / "trace.ct"
  if fileExists(tempDir / "trace.ct") and not fileExists(importedCtPath):
    copyFile(tempDir / "trace.ct", importedCtPath)

  result = trace.recordingId


proc importSessionFolder(manifestPath: string): string =
  ## M41: register a multi-recording ``session.toml`` and return the
  ## UUIDv7 recording-id of the *session* row.
  ##
  ## The individual ``[[trace]]`` members keep the ids the manifest gives
  ## them; the replay engine resolves them from the manifest at launch.
  ## See ``session_import`` for why the session is registered in place
  ## rather than copied into the recording store.
  var trace: Trace = nil
  try:
    trace = importSessionManifest(
      manifestPath,
      proc (message: string) = echo "ct host: ", message)
  except SessionManifestError as e:
    emitReplayProblemForHostFailure(e.msg)
    echo "ct host: error: ", e.msg
    quit(1)
  except CatchableError as e:
    emitReplayProblemForHostFailure(e.msg)
    echo "ct host: error: failed to open session manifest ", manifestPath,
      ": ", e.msg
    quit(1)
  if trace.isNil:
    echo "ct host: error: failed to register session ", manifestPath
    quit(1)
  echo "ct host: opened session ", manifestPath
  result = trace.recordingId

proc importTraceFolder(traceFolderPath: string): string =
  ## M-REC-2: returns the UUIDv7 recording-id assigned by importTrace.
  ## Import a trace folder into the database.
  ##
  ## Three folder shapes are accepted, in this order (see
  ## ``trace/trace_container``):
  ##
  ## * a ``session.toml`` multi-recording session manifest — the folder
  ##   describes several recordings, so opening any single one of them
  ##   would silently show a fraction of the program (M41);
  ## * a `.ct` CTFS container; metadata comes from its internal
  ##   `meta.dat` (M-REC-1.5 — the `trace_db_metadata.json` sidecar that
  ##   used to duplicate it is not accepted);
  ## * a legacy materialized `runtime_tracing` directory (`trace.bin`
  ##   plus its sidecars).
  ##
  ## If the folder contains an MCR trace (.ct file with CTFS magic),
  ## enrichment via `ct-mcr export --portable` is attempted first
  ## (best-effort).
  ##
  ## Returns the assigned trace ID.
  let fullPath = expandFilename(expandTilde(traceFolderPath))

  let shape = detectTraceFolderShape(fullPath)
  if shape.kind == TraceShapeSession:
    return importSessionFolder(shape.path)

  # Attempt MCR trace enrichment before import. This adds binaries and
  # debug symbols to the .ct container in-place. Best-effort: if ct-mcr
  # is not found or the folder has no MCR trace, this is a no-op.
  let enriched = enrichMcrTraceIfNeeded(fullPath)
  if enriched:
    echo "ct host: MCR trace enriched with portable binaries/symbols"

  case shape.kind
  of TraceShapeCtfs:
    # CTFS materialization writes `paths.json` for the frontend; the
    # importTrace path reads metadata fields directly from `meta.dat`.
    # Whether a sidecar was written does not matter here (a container that
    # names no sources still imports). A container the reader refuses raises
    # with the reader's reason, which the caller reports (`importOrQuit` for
    # `--trace-path`, the manifest handler for a manifest).
    discard materializeCtfsSources(shape.path, fullPath)
  of TraceShapeMaterialized:
    # The materialized shape ships its own `trace_paths.json`; there is
    # no container to extract sources from.
    discard
  else:
    echo "ct host: error: ", describeMissingTraceContainer(fullPath)
    quit(1)

  if shape.kind != TraceShapeMaterialized:
    normalizeImportedTracePaths(fullPath)

  # As in `importCtFile`: `importTrace` reads `meta.dat` (or the
  # materialized shape's metadata) itself and may refuse it, raising to the
  # caller.
  let trace = importTrace(
    fullPath,
    NO_RECORDING_ID,
    NO_PID,
    LangUnknown,
    traceKind = "rr")
  if trace.isNil:
    echo "ct host: error: failed to import trace from folder ", traceFolderPath
    quit(1)

  if shape.kind == TraceShapeMaterialized:
    # Normalize the *copy* in the recording store rather than the source
    # folder.  `normalizeImportedTracePaths` rewrites `paths.json` /
    # `trace_paths.json` and copies sources into `files/`; doing that in
    # place would mutate the recorder's (or a committed fixture's)
    # output as a side effect of merely opening it.  The CTFS branch
    # keeps its historical in-place behaviour, which `materializeCtfsSources`
    # already relies on.
    let importedFolder = $trace.outputFolder
    if importedFolder.len > 0 and importedFolder != fullPath:
      normalizeImportedTracePaths(importedFolder)

  result = trace.recordingId

proc jsonField(node: JsonNode, names: openArray[string]): JsonNode =
  if node.isNil or node.kind != JObject:
    return nil
  for name in names:
    if node.hasKey(name) and node[name].kind != JNull:
      return node[name]
  nil

proc jsonString(node: JsonNode, names: openArray[string]): string =
  let field = node.jsonField(names)
  if field.isNil:
    return ""
  case field.kind
  of JString:
    field.getStr()
  of JInt:
    $field.getInt()
  else:
    ""

proc firstObject(node: JsonNode, names: openArray[string]): JsonNode =
  let field = node.jsonField(names)
  if field.isNil or field.kind != JArray or field.len == 0 or field[0].kind != JObject:
    return nil
  field[0]

proc fileUriToPath(value: string): string =
  if value.startsWith("file://"):
    try:
      return decodeUrl(parseUri(value).path)
    except CatchableError:
      return value["file://".len .. ^1]
  value

proc inferStorageRoot(manifestPath: string, manifestKey: string): string =
  let envRoot = getEnv("CODETRACER_LOCAL_STORAGE_ROOT", "")
  if envRoot.len > 0:
    return expandFilename(expandTilde(envRoot))
  if manifestKey.len > 0:
    let fullPath = expandFilename(expandTilde(manifestPath))
    let normalizedFull = fullPath.replace('\\', '/')
    let normalizedKey = manifestKey.replace('\\', '/')
    if normalizedFull.endsWith(normalizedKey):
      let rootLen = normalizedFull.len - normalizedKey.len
      if rootLen > 0:
        return normalizedFull[0 ..< rootLen]
  manifestPath.parentDir

proc resolveLocalReference(reference, manifestPath, manifestKey: string): string =
  let local = fileUriToPath(reference)
  if local.len == 0:
    return ""
  if isAbsolute(local):
    return expandFilename(expandTilde(local))
  let root = inferStorageRoot(manifestPath, manifestKey)
  let rooted = root / local
  if fileExists(rooted) or dirExists(rooted):
    return rooted
  manifestPath.parentDir / local

proc findMaterializedTraceFolder(path: string): string =
  ## Resolve `path` to a directory holding a CTFS materialized trace, or to
  ## the `.ct` container itself when the user passes the file path directly.
  ## Materialized traces are CTFS-only: any folder must contain at least one
  ## `*.ct` file (legacy sidecar bundles are no longer accepted; see
  ## M-REC-1.5).
  if path.len == 0:
    return ""
  let fullPath = try:
      expandFilename(expandTilde(path))
    except OSError:
      expandTilde(path)
  let isDir = try:
      dirExists(fullPath)
    except OSError:
      false
  let isFile = try:
      fileExists(fullPath)
    except OSError:
      false

  proc dirHasCtFile(dir: string): bool =
    for entry in walkDir(dir):
      if entry.kind == pcFile and entry.path.endsWith(".ct"):
        return true
    false

  if isDir:
    if dirHasCtFile(fullPath):
      return fullPath
    for entry in walkDir(fullPath):
      if entry.kind in {pcDir, pcLinkToDir} and dirHasCtFile(entry.path):
        return entry.path
  elif isFile and fullPath.endsWith(".ct"):
    return fullPath
  ""

proc dirHasLegacyMaterializedTrace(dir: string): bool =
  ## A legacy `runtime_tracing` materialized trace folder carries
  ## `trace_metadata.json` plus a `trace.bin` payload.  The db-backend
  ## still opens these via its `from_events` path even though the
  ## CTFS-only import machinery (M-REC-1.5) does not, so `ct host` must be
  ## able to register such a folder for the hostable materialized-artifact
  ## flow (Observability M29/M34).
  if not fileExists(dir / "trace_metadata.json"):
    return false
  MATERIALIZED_TRACE_EVENT_FILES.anyIt(fileExists(dir / it))

proc refuseTestOracleOutput(dir: string) =
  ## Raise when `dir` holds test-oracle output rather than a recording, so
  ## the user is told what the folder is instead of "not a hostable trace".
  if fileExists(dir / TestOracleTraceFileName):
    raise newException(ValueError, testOracleRefusal(dir))

proc findLegacyMaterializedTraceFolder*(path: string): string =
  ## Resolve `path` to a directory holding a legacy materialized trace
  ## (`trace_metadata.json` + `trace.bin`).  Mirrors
  ## `findMaterializedTraceFolder` but for the pre-CTFS sidecar layout.
  ## Raises `ValueError` when the folder (or the one recording below it)
  ## is test-oracle `trace.json` output.
  if path.len == 0:
    return ""
  let fullPath = try:
      expandFilename(expandTilde(path))
    except OSError:
      expandTilde(path)
  let isDir = try: dirExists(fullPath) except OSError: false
  if isDir:
    if dirHasLegacyMaterializedTrace(fullPath):
      return fullPath
    refuseTestOracleOutput(fullPath)
    for entry in walkDir(fullPath):
      if entry.kind in {pcDir, pcLinkToDir}:
        if dirHasLegacyMaterializedTrace(entry.path):
          return entry.path
        refuseTestOracleOutput(entry.path)
  ""

proc importLegacyMaterializedFolder(traceFolderPath: string): string =
  ## Register a legacy `runtime_tracing` materialized trace folder
  ## (`trace_metadata.json` + `trace.bin` + `trace_paths.json`)
  ## into `trace_index.db` so `ct host` can serve it.
  ##
  ## M-REC-1.5 retired the JSON-sidecar path inside `importTrace`, which
  ## reads metadata from a CTFS `meta.dat`.  Legacy materialized traces
  ## have no `.ct` container, so they cannot go through that path — but
  ## the db-backend's replay engine still opens them.  We bridge the gap
  ## here: copy the folder under `<codetracerTraceDir>/<recording_id>/`
  ## and `recordTrace` it with the metadata read from the JSON sidecars.
  ##
  ## Returns the assigned UUIDv7 recording-id.
  let fullPath = try:
      expandFilename(expandTilde(traceFolderPath))
    except OSError:
      expandTilde(traceFolderPath)

  var program = ""
  var args: seq[string] = @[]
  var workdir = ""
  let metaPath = fullPath / "trace_metadata.json"
  try:
    let meta = parseJson(readFile(metaPath))
    if meta.kind == JObject:
      if meta.hasKey("program") and meta["program"].kind == JString:
        program = meta["program"].getStr()
      if meta.hasKey("workdir") and meta["workdir"].kind == JString:
        workdir = meta["workdir"].getStr()
      if meta.hasKey("args") and meta["args"].kind == JArray:
        for a in meta["args"]:
          if a.kind == JString:
            args.add(a.getStr())
  except CatchableError as e:
    echo "ct host: error: failed to parse ", metaPath, ": ", e.msg
    quit(1)
  if workdir.len == 0:
    workdir = program.parentDir

  var paths: seq[string] = @[]
  let pathsPath = fullPath / "trace_paths.json"
  if fileExists(pathsPath):
    try:
      let pathsJson = parseJson(readFile(pathsPath))
      if pathsJson.kind == JArray:
        for p in pathsJson:
          if p.kind == JString:
            paths.add(p.getStr())
    except CatchableError as e:
      echo "ct host: warning: failed to parse ", pathsPath, ": ", e.msg

  var lang = LangUnknown
  for p in paths:
    let detected = detectLangFromPath(p)
    if detected != LangUnknown:
      lang = detected
      break
  if lang == LangUnknown:
    lang = detectLangFromPath(program)

  let recordingId = trace_index.newID(test = false)
  let outputFolder = recordingFolder(codetracerTraceDir, recordingId)
  createDir(outputFolder)
  # Self-contained copy: the manifest's temp directory is removed once
  # `ct host` finishes importing, so the trace must survive on its own.
  copyDirContents(fullPath, outputFolder)
  normalizeImportedTracePaths(outputFolder)

  # Some "materialized" trace folders ship a `trace.bin` that is in fact a
  # CTFS container (it carries the CTFS magic `C0 DE 72 AC E2`), just
  # under a non-`.ct` name.  The db-backend's replay engine resolves the
  # trace container by the `.ct` extension, so expose such a payload as
  # `trace.ct` — the trace then flows through the normal CTFS path and
  # the calltrace/state panels populate.
  #
  # The 5-byte magic alone is NOT sufficient to identify a CTFS
  # container: the legacy `runtime_tracing` capnp binary format
  # (emitted as `trace.bin` by e.g. the Python recorder) shares the
  # same 5-byte `C0 DE 72 AC E2` prefix but uses version byte 0x00,
  # whereas a CTFS container declares its version at offset 5, and the
  # db-backend reads versions 5 and 6 (`ctfs-container.md` §1, §1a).
  # Copying a capnp-binary `trace.bin` to `trace.ct` makes the
  # db-backend's `is_codetracer_ctfs_file` reject it (unsupported CTFS
  # version) and wrongly fall through to the rr replay-worker path.
  # Require a genuine CTFS version byte before the rename.
  const ctfsMagic = "\xC0\xDE\x72\xAC\xE2"
  const ctfsVersions = {5'u8, 6'u8}
  if not fileExists(outputFolder / "trace.ct"):
    for payloadName in MATERIALIZED_TRACE_EVENT_FILES:
      let payloadPath = outputFolder / payloadName
      if fileExists(payloadPath):
        var isCtfsContainer = false
        try:
          let content = readFile(payloadPath)
          if content.len > ctfsMagic.len and
              content[0 ..< ctfsMagic.len] == ctfsMagic:
            let version = uint8(content[ctfsMagic.len])
            isCtfsContainer = version in ctfsVersions
        except CatchableError:
          isCtfsContainer = false
        if isCtfsContainer:
          copyFile(payloadPath, outputFolder / "trace.ct")
          echo "ct host: materialized payload ", payloadName,
            " is a CTFS container — exposed as trace.ct"
          break

  var sourceFolderSet = initHashSet[string]()
  for p in paths:
    if p.len > 0 and isAbsolute(p):
      sourceFolderSet.incl(p.parentDir)
  var sourceFolders = ""
  for folder in sourceFolderSet:
    if sourceFolders.len > 0:
      sourceFolders.add(" ")
    sourceFolders.add(folder)

  let trace = trace_index.recordTrace(
    recordingId,
    program = program,
    args = args,
    compileCommand = "",
    env = "",
    workdir = workdir,
    lang = lang,
    sourceFolders = sourceFolders,
    lowLevelFolder = "",
    outputFolder = outputFolder,
    test = false,
    imported = true,
    shellID = -1,
    rrPid = NO_PID,
    exitCode = -1,
    calltrace = true,
    calltraceMode = CalltraceMode.FullRecord,
    fileId = "")
  if trace.isNil:
    echo "ct host: error: failed to register legacy materialized trace from ",
      traceFolderPath
    quit(1)
  echo "ct host: registered legacy materialized trace from ", traceFolderPath
  result = trace.recordingId

proc applyReplayStartEnv(start: HostStartCoordinates) =
  if start.traceId.len > 0:
    putEnv("CODETRACER_START_TRACE_ID", start.traceId)
  if start.spanId.len > 0:
    putEnv("CODETRACER_START_SPAN_ID", start.spanId)
  if start.geid.len > 0:
    putEnv("CODETRACER_START_GEID", start.geid)
  if start.wallTimeUnixNs.len > 0:
    putEnv("CODETRACER_START_WALL_TIME_UNIX_NS", start.wallTimeUnixNs)
  if start.monotonicTimeNs.len > 0:
    putEnv("CODETRACER_START_MONOTONIC_TIME_NS", start.monotonicTimeNs)
  if start.materializedArtifactKey.len > 0:
    putEnv("CODETRACER_START_MATERIALIZED_ARTIFACT_KEY", start.materializedArtifactKey)
  if start.materializedMomentId.len > 0:
    putEnv("CODETRACER_START_MATERIALIZED_MOMENT_ID", start.materializedMomentId)

proc readReplayStart(node: JsonNode): HostStartCoordinates =
  if node.isNil or node.kind != JObject:
    return
  result.traceId = node.jsonString(["trace_id", "traceId"])
  result.spanId = node.jsonString(["span_id", "spanId"])
  result.geid = node.jsonString(["geid", "startGeid"])
  result.wallTimeUnixNs = node.jsonString(["wall_time_unix_ns", "wallTimeUnixNs", "timestamp_unix_nanos"])
  result.monotonicTimeNs = node.jsonString(["monotonic_time_ns", "monotonicTimeNs"])
  result.materializedMomentId = node.jsonString(["moment_id", "momentId", "materializedMomentId"])
  result.sliceKey = node.jsonString(["slice_key", "sliceKey"])

proc parseUintOrZero(value: string): uint64 =
  if value.len == 0:
    return 0'u64
  try:
    parseBiggestInt(value).uint64
  except CatchableError:
    0'u64

proc readStorageProtocolOptions(
    baseUrl, tenantId, token, protocol: string): StorageProtocolOptions =
  result.baseUrl =
    if baseUrl.len > 0: baseUrl
    else: getEnv("CODETRACER_STORAGE_BASE_URL", "")
  result.tenantId =
    if tenantId.len > 0: tenantId
    else: getEnv("CODETRACER_STORAGE_TENANT_ID", "")
  result.token =
    if token.len > 0: token
    else: getEnv("CODETRACER_STORAGE_REPLAY_TOKEN", "")
  result.protocol =
    if protocol.len > 0: protocol
    else: getEnv("CODETRACER_STORAGE_PROTOCOL", LOCAL_STORAGE_PROTOCOL)
  result.protocol = result.protocol.strip().toLowerAscii()
  if result.protocol != LOCAL_STORAGE_PROTOCOL:
    raise newException(ValueError,
      "unsupported storage protocol: " & result.protocol &
      " (supported: " & LOCAL_STORAGE_PROTOCOL & ")")
  result.baseUrl = result.baseUrl.strip(leading = false, trailing = true, chars = {'/'})

proc isRetainedObject(node: JsonNode): bool =
  let dataState = node.jsonString(["data_state", "dataState", "retentionStatus", "retention_status"])
  dataState.len == 0 or dataState in ["retained", "available"]

proc isUploadedObject(node: JsonNode): bool =
  let upload = node.jsonString(["upload", "uploadCompletionState", "upload_completion_state"])
  upload.len == 0 or upload in ["uploaded", "complete"]

proc requireReadableObject(node: JsonNode, label: string) =
  if node.isNil or node.kind != JObject:
    raise newException(ValueError, label & " is missing")
  if not node.isUploadedObject():
    raise newException(ValueError, label & " is not uploaded yet")
  if not node.isRetainedObject():
    raise newException(ValueError, label & " is expired or deleted")

proc objectKeyFromReference(reference: string): string =
  if reference.len == 0:
    return ""
  if reference.startsWith("http://") or reference.startsWith("https://"):
    return reference
  try:
    let parsed = parseUri(reference)
    if parsed.scheme.len > 0:
      return parsed.path.strip(leading = true, trailing = false, chars = {'/'})
  except CatchableError:
    discard
  reference.strip(leading = true, trailing = false, chars = {'/'})

proc storageObjectUrl(obj: JsonNode, options: StorageProtocolOptions): string =
  let uriValue = obj.jsonString(["uri"])
  if uriValue.startsWith("http://") or uriValue.startsWith("https://"):
    return uriValue

  if options.baseUrl.len == 0:
    raise newException(ValueError,
      "storage object requires --storage-base-url or CODETRACER_STORAGE_BASE_URL")
  if options.tenantId.len == 0:
    raise newException(ValueError,
      "storage object requires --storage-tenant-id or CODETRACER_STORAGE_TENANT_ID")

  let objectKey = objectKeyFromReference(
    if uriValue.len > 0: uriValue
    else: obj.jsonString(["objectKey", "object_key", "artifactKey", "artifact_key", "object_id", "path"]))
  if objectKey.len == 0:
    raise newException(ValueError, "storage object has no object key or URI")

  let serverId =
    if obj.hasKey("storageServerId"): obj.jsonString(["storageServerId"])
    elif obj.hasKey("storage_server_id"): obj.jsonString(["storage_server_id"])
    elif obj.hasKey("placement") and obj["placement"].kind == JObject:
      obj["placement"].jsonString(["server_id", "serverId"])
    else:
      ""
  let encodedKey = encodeUrl(objectKey)
  if serverId.len > 0:
    fmt"{options.baseUrl}/api/v1/observability/storage-policy/tenants/{options.tenantId}/{options.protocol}/servers/{serverId}/objects/{encodedKey}"
  else:
    fmt"{options.baseUrl}/api/v1/observability/storage-policy/tenants/{options.tenantId}/{options.protocol}/objects/{encodedKey}"

proc fetchStorageObjectTo(obj: JsonNode, options: StorageProtocolOptions,
                          label, path: string) =
  ## Writes the storage object `obj` names to `path` (`storage_fetch`: the
  ## token only to the storage base URL's origin, streamed, limited, at most
  ## one redirect and that one without the token).
  requireReadableObject(obj, label)
  let url = storageObjectUrl(obj, options)
  echo "ct host: fetching ", label, " from storage: ", url
  fetchStorageUrlTo(url, path, label, options.baseUrl, options.token)

proc writeStorageObjectToTemp(
    obj: JsonNode, options: StorageProtocolOptions, label, suffix: string): string =
  ## The fetched file, in a new private folder of its own (removed when the
  ## fetch raises; the caller removes it after the import).
  proc fetchInto(tempDir: string): string =
    result = tempDir / (label.replace(" ", "-") & suffix)
    fetchStorageObjectTo(obj, options, label, result)
  fetchIntoPrivateFolder(fetchInto)

proc checkedRelativeStoragePath(obj: JsonNode, label: string): string =
  let raw = block:
    let value = obj.jsonString(["relativePath", "relative_path", "payloadPath", "payload_path", "name"])
    if value.len > 0: value else: obj.jsonString(["path"])
  if raw.len == 0 or isAbsolute(raw):
    raise newException(ValueError, label & " has invalid relative path")
  result = raw.replace('\\', '/').strip(leading = true, trailing = false, chars = {'/'})
  if result.len == 0 or result.startsWith("../") or result == ".." or result.contains("/../"):
    raise newException(ValueError, label & " has invalid relative path")

proc fetchStorageSupportFiles(
    owner: JsonNode, options: StorageProtocolOptions, tempDir: string) =
  let supportFiles = owner.jsonField(["supportFiles", "support_files", "companionFiles", "companion_files"])
  if supportFiles.isNil:
    return
  if supportFiles.kind != JArray:
    raise newException(ValueError, "storage support files must be an array")

  for item in supportFiles:
    if item.kind != JObject:
      raise newException(ValueError, "storage support file entry must be an object")
    let relative = checkedRelativeStoragePath(item, "storage support file")
    let target = tempDir / relative
    createDir(target.parentDir)
    fetchStorageObjectTo(item, options, "storage support file " & relative, target)

proc writeStorageObjectToTempWithSupport(
    obj: JsonNode,
    supportOwner: JsonNode,
    options: StorageProtocolOptions,
    label,
    suffix: string): string =
  ## As `writeStorageObjectToTemp`, with the object's support files beside it.
  proc fetchInto(tempDir: string): string =
    fetchStorageSupportFiles(supportOwner, options, tempDir)
    result = tempDir / (label.replace(" ", "-") & suffix)
    fetchStorageObjectTo(obj, options, label, result)
  fetchIntoPrivateFolder(fetchInto)

proc materializedPayloadFileName(obj: JsonNode): string =
  let raw = block:
    let relative = obj.jsonString(["relativePath", "relative_path", "payloadPath", "payload_path", "name"])
    if relative.len > 0: relative
    else: obj.jsonString(["objectKey", "object_key", "artifactKey", "artifact_key", "uri", "path", "object_id"])
  let fileName = raw.replace('\\', '/').splitFile.name & raw.replace('\\', '/').splitFile.ext
  if fileName == TestOracleTraceFileName:
    raise newException(ValueError, testOracleRefusal(raw))
  if fileName in MATERIALIZED_TRACE_EVENT_FILES:
    return fileName
  if raw.endsWith(".ct"):
    return "materialized.ct"
  "trace.bin"

proc materializePayloadTracePathAliases(tempDir, payloadPath: string) =
  ## M-REC-1.5: `paths.json` replaces the retired `trace_paths.json`.
  let runtimePathsPath = tempDir / "paths.json"
  if not fileExists(runtimePathsPath):
    return

  let payloadFileName = payloadPath.extractFilename
  var tracePaths: JsonNode
  try:
    tracePaths = parseJson(readFile(runtimePathsPath))
  except CatchableError as e:
    echo "WARNING: failed to parse paths.json for materialized payload aliases: ", e.msg
    return

  if tracePaths.kind != JArray:
    return

  for pathNode in tracePaths:
    if pathNode.kind != JString:
      continue
    let rawPath = pathNode.getStr()
    if rawPath.len == 0:
      continue

    let normalized = rawPath.replace('\\', '/')
    if normalized.extractFilename != payloadFileName:
      continue

    let targetPath =
      if isAbsoluteTracePath(normalized): normalized
      else: tempDir / normalized
    if fileExists(targetPath):
      continue

    try:
      createDir(targetPath.parentDir)
      copyFile(payloadPath, targetPath)
    except CatchableError as e:
      echo fmt"WARNING: failed to materialize payload trace path alias {normalized}: ", e.msg

proc writeMaterializedStorageArtifactToTemp(
    obj: JsonNode,
    supportOwner: JsonNode,
    options: StorageProtocolOptions,
    label: string): string =
  ## As `writeStorageObjectToTempWithSupport`, for a materialized payload.
  proc fetchInto(tempDir: string): string =
    fetchStorageSupportFiles(supportOwner, options, tempDir)
    result = tempDir / materializedPayloadFileName(obj)
    fetchStorageObjectTo(obj, options, label, result)
    materializePayloadTracePathAliases(tempDir, result)
  fetchIntoPrivateFolder(fetchInto)

proc importDownloadedCtFile(path: string): string =
  ## `importCtFile` for a `.ct` file fetched from storage into a private
  ## folder of its own (`writeStorageObjectToTemp…`): the folder is removed
  ## once the import returns or raises, as the import keeps a copy.
  importFromPrivateFolder(path, importCtFile)

proc importMaterializedStorageObject(
    obj: JsonNode,
    options: StorageProtocolOptions,
    label: string,
    supportOwner: JsonNode = nil): string =
  ## M-REC-2: returns the UUIDv7 recording-id assigned by importTrace.
  let reference = obj.jsonString(["objectKey", "object_key", "artifactKey", "artifact_key", "uri", "path", "object_id"])
  let owner = if supportOwner.isNil: obj else: supportOwner
  let path =
    if reference.endsWith(".ct"):
      writeStorageObjectToTemp(obj, options, label, ".ct")
    else:
      writeMaterializedStorageArtifactToTemp(obj, owner, options, label)
  # `path` is a file in a private folder of its own; every import below
  # copies what it keeps, so the folder is removed when it returns or raises.
  defer:
    try: removeDir(path.parentDir) except CatchableError: discard
  let traceFolder = findMaterializedTraceFolder(path)
  if traceFolder.len > 0:
    if traceFolder.endsWith(".ct"):
      return importCtFile(traceFolder)
    else:
      return importTraceFolder(traceFolder)
  # The storage download writes the materialized payload plus its
  # support files (trace_metadata.json, trace_paths.json, sources) into
  # a temp directory; `path` is the payload file itself, so probe its
  # parent for the legacy `runtime_tracing` materialized layout.
  let legacyFolder = findLegacyMaterializedTraceFolder(path.parentDir)
  if legacyFolder.len > 0:
    return importLegacyMaterializedFolder(legacyFolder)
  raise newException(ValueError,
    label & " is not a hostable CodeTracer trace folder or .ct artifact")

proc selectedSegment(segments: JsonNode, start: HostStartCoordinates): JsonNode =
  let requestedGeid = parseUintOrZero(start.geid)
  for segment in segments:
    if segment.kind != JObject:
      continue
    if requestedGeid > 0:
      let geidStart = parseUintOrZero(segment.jsonString(["geid_start", "geidStart", "startGeid"]))
      let geidEnd = parseUintOrZero(segment.jsonString(["geid_end", "geidEnd", "endGeid"]))
      if requestedGeid >= geidStart and (geidEnd == 0'u64 or requestedGeid <= geidEnd):
        return segment
    elif result.isNil:
      result = segment
  if result.isNil and segments.len > 0:
    result = segments[0]

proc importShardedSegment(
    segment: JsonNode, options: StorageProtocolOptions): string =
  ## M-REC-2: returns the UUIDv7 recording-id assigned by importTrace.
  if segment.isNil:
    raise newException(ValueError, "sharded_split_ctfs manifest has no selected segment")
  let shards = segment.jsonField(["shards"])
  if shards.isNil or shards.kind != JArray or shards.len == 0:
    raise newException(ValueError, "selected sharded_split_ctfs segment has no shards")

  # Each shard is fetched to a file of its own and appended to the segment,
  # so that no shard and not the segment is held in memory as a whole.
  let tempDir = newPrivateTempDir("ct-host-storage-")
  defer:
    try: removeDir(tempDir) except CatchableError: discard
  let path = tempDir / "sharded-segment.ct"
  let shardPath = tempDir / "shard.part"
  var segmentFile = open(path, fmWrite)
  try:
    for shard in shards:
      let replicas = shard.jsonField(["replicas"])
      if replicas.isNil or replicas.kind != JArray or replicas.len == 0:
        raise newException(ValueError, "selected sharded_split_ctfs shard has no replicas")
      var lastError = ""
      var read = false
      for replica in replicas:
        try:
          fetchStorageObjectTo(replica, options, "CTFS shard replica", shardPath)
          read = true
          break
        except CatchableError as e:
          lastError = e.msg
          echo "ct host: CTFS shard replica read failed; trying next replica: ", lastError
      if not read:
        raise newException(ValueError, "no readable CTFS shard replica: " & lastError)
      var shardFile = open(shardPath, fmRead)
      try:
        var buffer = newString(DownloadChunkBytes)
        while true:
          let got = shardFile.readBuffer(buffer[0].addr, buffer.len)
          if got <= 0:
            break
          if segmentFile.writeBuffer(buffer[0].addr, got) != got:
            raise newException(IOError, "could not write " & path)
      finally:
        shardFile.close()
      removeFile(shardPath)
  finally:
    segmentFile.close()

  fetchStorageSupportFiles(segment, options, tempDir)
  result = importCtFile(path)

proc resolveSharedManifest(
    manifestPath: string,
    manifest: JsonNode,
    storageOptions: StorageProtocolOptions): HostResolvedTrace =
  let source = manifest.jsonField(["source"])
  if source.isNil or source.kind != JObject:
    raise newException(ValueError, "shared manifest missing source")
  let kind = source.jsonString(["kind"])
  let manifestKey = manifest.jsonString(["manifestS3Key", "manifest_s3_key"])
  let manifestStart = readReplayStart(manifest.jsonField(["replay_start", "replayStart"]))

  case kind
  of "single_ctfs":
    let fileNode = source.jsonField(["file"])
    if fileNode.isNil:
      raise newException(ValueError, "single_ctfs manifest missing file")
    let path = resolveLocalReference(fileNode.jsonString(["uri", "path", "object_id"]), manifestPath, manifestKey)
    if path.len > 0 and fileExists(path):
      result.recordingId = importCtFile(path)
    else:
      let storagePath = writeStorageObjectToTemp(fileNode, storageOptions, "single CTFS file", ".ct")
      result.recordingId = importDownloadedCtFile(storagePath)
    result.start = readReplayStart(source.jsonField(["replay_start", "replayStart"]))
    if result.start.traceId.len == 0 and result.start.geid.len == 0:
      result.start = manifestStart
  of "split_ctfs":
    let segments = source.jsonField(["segments"])
    if segments.isNil or segments.kind != JArray or segments.len == 0:
      raise newException(ValueError, "split_ctfs manifest missing segments")
    var start = readReplayStart(source.jsonField(["replay_start", "replayStart"]))
    if start.traceId.len == 0 and start.geid.len == 0:
      start = manifestStart
    let requestedGeid = parseUintOrZero(start.geid)
    var selected: JsonNode = nil
    for segment in segments:
      if segment.kind != JObject:
        continue
      if requestedGeid > 0:
        let geidStart = parseUintOrZero(segment.jsonString(["geid_start", "geidStart", "startGeid"]))
        let geidEnd = parseUintOrZero(segment.jsonString(["geid_end", "geidEnd", "endGeid"]))
        if requestedGeid >= geidStart and (geidEnd == 0'u64 or requestedGeid <= geidEnd):
          selected = segment
          break
      elif selected.isNil:
        selected = segment
    if selected.isNil:
      selected = segments[0]
    let fileNode = selected.jsonField(["file"])
    let path = resolveLocalReference(fileNode.jsonString(["uri", "path", "object_id"]), manifestPath, manifestKey)
    if path.len > 0 and fileExists(path):
      echo "ct host: selected split_ctfs segment: ", path
      result.recordingId = importCtFile(path)
    else:
      let storagePath = writeStorageObjectToTempWithSupport(fileNode, selected, storageOptions, "split CTFS segment", ".ct")
      echo "ct host: selected split_ctfs segment: ", storagePath
      result.recordingId = importDownloadedCtFile(storagePath)
    result.start = start
  of "materialized_artifact":
    let artifactNode = source.jsonField(["artifact"])
    if artifactNode.isNil:
      raise newException(ValueError, "materialized_artifact manifest missing artifact")
    let path = resolveLocalReference(artifactNode.jsonString(["uri", "path", "object_id"]), manifestPath, manifestKey)
    let traceFolder = findMaterializedTraceFolder(path)
    if traceFolder.len > 0:
      if traceFolder.endsWith(".ct"):
        result.recordingId = importCtFile(traceFolder)
      else:
        result.recordingId = importTraceFolder(traceFolder)
    else:
      # No CTFS container present: fall back to a legacy `runtime_tracing`
      # materialized folder (trace_metadata.json + trace.bin)
      # before reaching for the storage-protocol path, so a local
      # materialized_artifact manifest works without --storage-base-url.
      let legacyFolder = findLegacyMaterializedTraceFolder(path)
      if legacyFolder.len > 0:
        result.recordingId = importLegacyMaterializedFolder(legacyFolder)
      else:
        result.recordingId = importMaterializedStorageObject(artifactNode, storageOptions, "materialized artifact", source)
    result.start = readReplayStart(source.jsonField(["replay_start", "replayStart"]))
    if result.start.traceId.len == 0 and result.start.materializedMomentId.len == 0:
      result.start = manifestStart
    result.start.materializedArtifactKey = artifactNode.jsonString(["object_id", "uri", "path"])
  of "sharded_split_ctfs":
    let segments = source.jsonField(["segments"])
    if segments.isNil or segments.kind != JArray or segments.len == 0:
      raise newException(ValueError, "sharded_split_ctfs manifest missing segments")
    var start = readReplayStart(source.jsonField(["replay_start", "replayStart"]))
    if start.traceId.len == 0 and start.geid.len == 0:
      start = manifestStart
    result.recordingId = importShardedSegment(selectedSegment(segments, start), storageOptions)
    result.start = start
  else:
    raise newException(ValueError, "unsupported shared manifest source kind: " & kind)

proc selectMcrSlice(manifest: JsonNode, start: HostStartCoordinates,
                    keySource: string): JsonNode =
  ## The slice of a recording manifest's `mcrSlices` to import, or nil when it
  ## lists none. Recording-manifest slices carry no geid range, so `ct host`
  ## cannot find the slice holding the start geid by itself: the replay start
  ## names it (`replay_start.slice_key`, which the replay agent takes from the
  ## slice the debug-session lookup resolved, or `CODETRACER_START_SLICE_KEY`
  ## when the manifest names none; CLI/ct/host.md, "The start position"). A
  ## named slice the manifest does not list is refused rather than answered
  ## with another slice, whose replay would refuse the start geid; the refusal
  ## names `keySource`, where the key came from. Without a name, the first
  ## slice.
  if start.sliceKey.len == 0:
    return manifest.firstObject(["mcrSlices", "mcr_slices"])
  let slices = manifest.jsonField(["mcrSlices", "mcr_slices"])
  if not slices.isNil and slices.kind == JArray:
    for slice in slices:
      if slice.kind == JObject and
          slice.jsonString(["sliceKey", "slice_key"]) == start.sliceKey:
        return slice
  raise newException(ValueError,
    "mcr_slices manifest does not list the slice " & keySource & " names: " &
    start.sliceKey)

proc resolveRecordingManifest(
    manifestPath: string,
    manifest: JsonNode,
    storageOptions: StorageProtocolOptions): HostResolvedTrace =
  let kind = manifest.jsonString(["kind"])
  let manifestKey = manifest.jsonString(["manifestS3Key", "manifest_s3_key"])
  if manifest.jsonString(["uploadCompletionState", "upload_completion_state"]) notin ["", "complete"]:
    raise newException(ValueError, "recording manifest is not complete")
  if manifest.jsonString(["retentionStatus", "retention_status"]) in ["missing", "expired"]:
    raise newException(ValueError, "recording manifest is missing or expired")
  case kind
  of "mcr_slices":
    var start = readReplayStart(manifest.jsonField(["replayStart", "replay_start"]))
    # A stored recording manifest (`CODETRACER_LOCAL_MANIFEST_PATH`) is handed
    # over as recorded, so its replay start names no slice; the replay agent
    # exports the slice the request named beside it. The manifest's own value
    # wins, and the refusal says which of the two named a slice it does not
    # list (CLI/ct/host.md, "The start position").
    var keySource = "its replay start"
    if start.sliceKey.len == 0:
      start.sliceKey = getEnv("CODETRACER_START_SLICE_KEY", "")
      keySource = "CODETRACER_START_SLICE_KEY"
    let shardedSegments = manifest.jsonField(["shardedMcrSegments", "sharded_mcr_segments"])
    if not shardedSegments.isNil and shardedSegments.kind == JArray and shardedSegments.len > 0:
      # Sharded segments carry geid ranges, so the geid selects; a slice key
      # names no segment.
      result.recordingId = importShardedSegment(selectedSegment(shardedSegments, start), storageOptions)
    else:
      let slice = selectMcrSlice(manifest, start, keySource)
      if slice.isNil:
        raise newException(ValueError, "mcr_slices manifest has no retained slices")
      requireReadableObject(slice, "MCR slice")
      let sliceKey = slice.jsonString(["sliceKey", "slice_key"])
      echo "ct host: selected mcr slice: ", sliceKey
      let path = resolveLocalReference(sliceKey, manifestPath, manifestKey)
      if path.len > 0 and fileExists(path):
        result.recordingId = importCtFile(path)
      else:
        let obj = %*{
          "objectKey": sliceKey,
          "uploadCompletionState": slice.jsonString(["uploadCompletionState", "upload_completion_state"]),
          "retentionStatus": slice.jsonString(["retentionStatus", "retention_status"])
        }
        result.recordingId = importDownloadedCtFile(writeStorageObjectToTemp(obj, storageOptions, "MCR slice", ".ct"))
    result.start = start
  of "materialized_trace":
    let artifact = manifest.firstObject(["materializedTraceArtifacts", "materialized_trace_artifacts"])
    if artifact.isNil:
      raise newException(ValueError, "materialized_trace manifest has no local artifacts")
    let path = resolveLocalReference(artifact.jsonString(["artifactKey", "artifact_key"]), manifestPath, manifestKey)
    let traceFolder = findMaterializedTraceFolder(path)
    if traceFolder.len > 0:
      if traceFolder.endsWith(".ct"):
        result.recordingId = importCtFile(traceFolder)
      else:
        result.recordingId = importTraceFolder(traceFolder)
    else:
      let legacyFolder = findLegacyMaterializedTraceFolder(path)
      if legacyFolder.len > 0:
        result.recordingId = importLegacyMaterializedFolder(legacyFolder)
      else:
        result.recordingId = importMaterializedStorageObject(artifact, storageOptions, "materialized artifact")
    result.start = readReplayStart(artifact.jsonField(["replayStart", "replay_start"]))
    if result.start.materializedMomentId.len == 0:
      result.start = readReplayStart(manifest.jsonField(["replayStart", "replay_start"]))
    result.start.materializedArtifactKey = artifact.jsonString(["artifactKey", "artifact_key"])
  else:
    raise newException(ValueError, "unsupported recording manifest kind: " & kind)

proc importLocalManifest(
    manifestPath: string,
    storageOptions: StorageProtocolOptions = StorageProtocolOptions()): HostResolvedTrace =
  let fullPath = expandFilename(expandTilde(manifestPath))
  let manifest = parseJson(readFile(fullPath))
  if manifest.jsonString(["schema"]) == "codetracer.trace-storage.v1":
    result = resolveSharedManifest(fullPath, manifest, storageOptions)
  else:
    result = resolveRecordingManifest(fullPath, manifest, storageOptions)
  applyReplayStartEnv(result.start)
  echo "ct host: loaded local manifest: ", fullPath
  flushFile(stdout)


when defined(posix):
  from std/posix import Pid, Sigaction, sigaction, sigemptyset, SA_RESTART,
    SIG_DFL, SIGTERM, SIGINT, SIGHUP, kill

  var terminationSignalTarget: Pid = 0
    ## The node server's pid, once it runs; read by the signal handler, so a
    ## plain integer and nothing the GC owns.

  proc forwardTerminationSignal(signal: cint) {.noconv, stackTrace: off.} =
    ## Only `kill(2)`, which is async-signal-safe
    ## (https://man7.org/linux/man-pages/man7/signal-safety.7.html), and no
    ## stack-trace frame bookkeeping around it.
    let target = terminationSignalTarget
    if target > 0:
      discard posix.kill(target, signal)

  proc forwardTerminationSignals(child: int) =
    ## `ct host` and what it started end together (`CLI/ct/host.md`, "Corner
    ## Cases"). A supervisor or a test fixture stops `ct host` by signalling
    ## its pid, not its process group, so the signal reaches `ct host` alone;
    ## it is handed on to the node server, whose own handlers stop the
    ## session-manager and the replays beneath it. `ct host` itself then
    ## returns from waiting for the node server as it does after any other
    ## exit. SA_RESTART keeps that wait from failing with EINTR.
    ##
    ## SIGKILL cannot be forwarded, and a forwarded signal stops only a wrapper
    ## when `CODETRACER_NODE_EXE_PATH` names one that forks node; the node
    ## server covers both by watching for `ct host` to go away
    ## (`src/frontend/index/server_lifetime.nim`).
    terminationSignalTarget = Pid(child)
    var action: Sigaction
    action.sa_handler = forwardTerminationSignal
    discard sigemptyset(action.sa_mask)
    action.sa_flags = SA_RESTART
    for signal in [SIGTERM, SIGINT, SIGHUP]:
      discard sigaction(signal, action, nil)

  proc stopForwardingTerminationSignals() =
    ## Once the node server has been reaped its pid may be reused, so a late
    ## signal must not be handed on to whatever holds that pid now: it ends
    ## `ct host` the default way instead, the only process left to end.
    terminationSignalTarget = 0
    var action: Sigaction
    action.sa_handler = SIG_DFL
    discard sigemptyset(action.sa_mask)
    for signal in [SIGTERM, SIGINT, SIGHUP]:
      discard sigaction(signal, action, nil)

proc hostCommand*(
    port: int,
    bindAddressFlag: string,
    backendSocketPort: Option[int],
    frontendSocketPort: Option[int],
    frontendSocketParameters: string,
    traceArg: string,
    idleTimeoutRaw: string,
    tracePath: string = "",
    manifestPath: string = "",
    storageBaseUrl: string = "",
    storageTenantId: string = "",
    storageToken: string = "",
    storageProtocol: string = "") =

  putEnv("NODE_PATH", nodeModulesPath)
  putEnv("CODETRACER_PREFIX", codetracerPrefix)

  let isSetBackendSocketPort = backendSocketPort.isSome
  let isSetFrontendSocketPort = frontendSocketPort.isSome
  let backendSocketPort = if backendSocketPort.isSome:
      backendSocketPort.get
    else:
      DEFAULT_SOCKET_PORT
  let frontendSocketPort = if frontendSocketPort.isSome:
      frontendSocketPort.get
    else:
      DEFAULT_SOCKET_PORT
  # M-REC-2: ``traceId`` is a UUIDv7 recording-id string; empty means
  # "no trace specified yet".  Was an int sentinel ``-1`` pre-M-REC-2.
  var traceId = ""
  let bindAddress = resolveHostBind(
    bindAddressFlag, getEnv("CODETRACER_HOST_BIND", ""))
  let envIdleTimeout = getEnv("CODETRACER_HOST_IDLE_TIMEOUT", "")
  let parsedIdleTimeout = parseIdleTimeoutMs(
    if idleTimeoutRaw.len > 0: idleTimeoutRaw else: envIdleTimeout)
  if not parsedIdleTimeout.ok:
    echo "ct host: error: ", parsedIdleTimeout.error
    quit(1)
  let idleTimeoutMs = parsedIdleTimeout.value
  var storageOptions: StorageProtocolOptions
  try:
    storageOptions = readStorageProtocolOptions(
      storageBaseUrl, storageTenantId, storageToken, storageProtocol)
  except CatchableError as e:
    echo "ct host: error: ", e.msg
    quit(1)

  # `-1` is what `--port`'s default looks like and means "the operator said
  # nothing"; anything else negative is a caller mistake. The resolution below
  # turns absence into auto-assign.
  if port < -1:
    echo fmt"ct host: error: no valid port specified: {port}"
    quit(1)
  let resolvedPort = resolveHostPort(port, getEnv("CODETRACER_HOST_PORT", ""))
  if resolvedPort.error.len > 0:
    echo "ct host: error: ", resolvedPort.error
    quit(1)

  if isSetBackendSocketPort and not isSetFrontendSocketPort or
      not isSetBackendSocketPort and isSetFrontendSocketPort:
    echo "ct host: error: pass either both backend and frontend port or neither"
    quit(1)

  let localManifestPath =
    if manifestPath.len > 0:
      manifestPath
    elif tracePath.len > 0 and fileExists(tracePath) and tracePath.endsWith(".json"):
      tracePath
    elif getEnv("CODETRACER_LOCAL_MANIFEST_PATH", "").len > 0:
      getEnv("CODETRACER_LOCAL_MANIFEST_PATH")
    else:
      ""

  if localManifestPath.len > 0:
    try:
      let resolved = importLocalManifest(localManifestPath, storageOptions)
      traceId = resolved.recordingId
      echo "ct host: imported manifest trace as trace id ", traceId
      flushFile(stdout)
    except CatchableError as e:
      emitReplayProblemForHostFailure(e.msg)
      echo "ct host: error: failed to load local manifest: ", e.msg
      quit(1)
  elif tracePath.len > 0:
    # --trace-path provided: auto-import the trace before hosting.
    #
    # M41: a `session.toml` names several recordings that are opened as
    # one session, so it is checked before the single-recording shapes —
    # both when passed directly and when it sits in the folder the
    # caller passed.  `findSessionManifest` accepts either spelling.
    let sessionManifest = findSessionManifest(tracePath)
    if sessionManifest.len > 0:
      echo "ct host: importing session manifest: ", sessionManifest
      traceId = importSessionFolder(sessionManifest)
      echo "ct host: imported as trace id ", traceId
    elif fileExists(tracePath) and tracePath.endsWith(".ct"):
      echo "ct host: importing .ct file: ", tracePath
      traceId = importOrQuit(tracePath):
        importCtFile(tracePath)
      echo "ct host: imported as trace id ", traceId
    elif dirExists(tracePath):
      echo "ct host: importing trace folder: ", tracePath
      traceId = importOrQuit(tracePath):
        importTraceFolder(tracePath)
      echo "ct host: imported as trace id ", traceId
    else:
      echo "ct host: error: --trace-path not found: ", tracePath
      quit(1)
  elif traceArg.len > 0:
    # M-REC-2: ``traceArg`` is now either a UUIDv7 recording-id
    # (canonical 36-char form) or a folder path.  We try the DB by
    # both interpretations: id-first (no slashes), folder-second.
    if not (traceArg.contains('/') or traceArg.contains('\\')):
      let directTrace = trace_index.find(traceArg, test=false)
      if not directTrace.isNil:
        traceId = directTrace.recordingId
    if traceId.len == 0:
      let traceFolder = traceArg
      var traceFolderFullPath = ""
      try:
        traceFolderFullPath = expandFilename(expandTilde(traceFolder))
      except OsError as e:
        echo "ct host error: folder os error: ", e.msg
        quit(1)
      var trace = trace_index.findByPath(traceFolderFullPath, test=false)
      if trace.isNil:
        trace = trace_index.findByPath(traceFolderFullPath & "/", test=false)
        if trace.isNil:
          echo "ct host error: trace not found: maybe you should import it first"
          quit(1)
      traceId = trace.recordingId
  else:
    echo "ct host: error: no trace specified. " &
      "Provide a trace ID or folder as a positional argument, " &
      "or use --trace-path to auto-import a .ct file or trace folder."
    quit(1)

  let callerPid = getCurrentProcessId()
  echo "server index ", codetracerExeDir

  # ``ct host`` passes the trace identity and listening ports to the
  # Electron index process via explicit CLI arguments
  # (``$traceId --port ... --backend-socket-port ... --frontend-socket-port ...``).
  # The ``CODETRACER_RECORDING_ID`` env var, which leaks into our
  # environment from the ReplayAgent docker entrypoint
  # (``apps/ReplayAgent/ReplaySessionRunner.cs::AddTraceEnvironment`` —
  # the .NET runner sets ``-e CODETRACER_RECORDING_ID=<uuid>`` on the
  # container, and the same variable is preserved by the
  # ``replay-entrypoint.sh`` ``exec ct host`` boundary), would otherwise
  # short-circuit ``src/frontend/index/args.nim::parseArgs`` via its
  # early ``return`` branch: the env var triggers a fast-path that
  # records ``recordingID`` and skips the entire argv loop, leaving
  # ``data.startOptions.port`` at its zero default.  The visible symptom
  # is the index process logging ``listening on localhost:0`` instead of
  # the port the test/runner requested, which then fails browser
  # connection (Playwright cannot reach an unknown port).
  #
  # We strip the variable (and its companion ``CODETRACER_CALLER_PID``)
  # from the *child* env only — mutating the in-process environment with
  # ``delEnv`` would change behaviour for any other code that reads the
  # variable later in ``ct host`` (storage import, mcr enrichment) and
  # would also affect subsequent ``startProcess`` calls under
  # ``ct host``-like wrappers.  Passing a scoped ``StringTableRef`` to
  # ``startProcess`` ensures only the spawned ``node server_index.js``
  # sees the filter; ``ct host``'s own environment is untouched.  This
  # makes the host's CLI argument flow authoritative for the spawned
  # index without side effects on other code paths.
  var childEnv = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key == "CODETRACER_RECORDING_ID" or key == "CODETRACER_CALLER_PID":
      continue
    childEnv[key] = value

  var process = startProcess(
    nodeExe(),
    workingDir = codetracerInstallDir,
    args = @[
      codetracerExeDir / "server_index.js",
      $traceId,
      "--port",
      $resolvedPort.port,
      # Threaded through so the DEFAULT is loopback rather than whatever Node
      # does when the host argument is absent, which is every interface. See
      # CLI/ct/host.md: "a trace contains the recorded program's memory and
      # I/O", so exposing it is an explicit choice.
      "--bind",
      bindAddress,
      "--frontend-socket-port",
      $frontendSocketPort,
      "--frontend-socket-parameters",
      frontendSocketParameters,
      # "--backend-socket-host",
      # backendSocketHost,
      "--backend-socket-port",
      $backendSocketPort,
      "--caller-pid",
      $callerPid,
      "--idle-timeout-ms",
      $idleTimeoutMs
    ],
    env = childEnv,
    options={poParentStreams})
  var electronPid = process.processID
  when defined(posix):
    forwardTerminationSignals(electronPid)
  let exitStatus = waitForExit(process)
  when defined(posix):
    stopForwardingTerminationSignals()
  echo "status code:", exitStatus
  # The server's failure is `ct host`'s: a server that exits non-zero could
  # not serve (its session manager could not start, its log says why), and a
  # supervisor or a test reads that from `ct host`'s exit status, not from a
  # line in its output.
  if exitStatus != 0:
    quit(exitStatus)
