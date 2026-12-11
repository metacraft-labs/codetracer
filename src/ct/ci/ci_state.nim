## CI run state file management.
##
## Persists the active CI run context to disk so that commands like
## ``ct ci exec``, ``ct ci log``, ``ct ci finish`` can operate without
## requiring the run ID to be passed explicitly every time.
##
## State file location (in priority order):
## 1. ``$CODETRACER_STATE_DIR/ci-run.json``
## 2. ``$CODETRACER_HOME/state/ci/ci-run.json``
## 3. ``$HOME/.codetracer-ci/ci-run.json``
##
## The file names the run (``runId``, ``tenantId``, ``baseUrl``) and the log
## sequence counter, and nothing else: no credential. Every ``ct ci`` command
## authenticates with the token it resolves itself (``--token``,
## ``CODETRACER_TOKEN`` or the stored login, ``ci_commands.resolveToken``), so
## a copy of it here would only be one more file to keep private.
##
## The file is kept private to its owner (``0600``) and replaced atomically
## (``common/private_file``): commands such as ``ct ci exec`` rewrite it on
## every log flush, and a reader must never see a half-written file. A file an
## older ``ct`` left with the default mode, or with a copy of the token, is
## narrowed and rewritten without the copy by the next command that loads it.

import std/[json, os]
import ../../common/[ct_home, private_file]

type
  CIRunState* = object
    ## Serialisable state for the currently active CI run.
    runId*: string
    tenantId*: string
    baseUrl*: string
    sequenceCounter*: int

  CIStateError* = object of CatchableError
    ## Raised when state operations fail (missing file, corrupt JSON, etc.).

const
  LegacyTokenKey = "token"
    ## The key under which ``ct`` versions before this one kept a copy of the
    ## CI token. Read only to drop it.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc stateDir*(): string =
  ## Returns the directory where the CI state file is stored.
  let envDir = getEnv("CODETRACER_STATE_DIR", "")
  if envDir.len > 0:
    return envDir
  # `$CODETRACER_HOME/state/ci` relocates it with every other per-user location.
  let ctHomeState = ctHomeArea(chaState)
  if ctHomeState.len > 0:
    return ctHomeState / "ci"
  return getHomeDir() / ".codetracer-ci"

proc stateFilePath*(): string =
  ## The run state file, ``stateDir() / "ci-run.json"``.
  stateDir() / "ci-run.json"

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc hasActiveRun*(): bool =
  ## Returns true if a CI run state file exists on disk.
  fileExists(stateFilePath())

proc saveState*(state: CIRunState) =
  ## Persists the run state to disk, creating the directory if needed. The
  ## file is private to its owner and replaced atomically (see the module
  ## header); a directory this creates is the owner's only, too.
  let dir = stateDir()
  if not dirExists(dir):
    createDir(dir)
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  let node = %*{
    "runId": state.runId,
    "tenantId": state.tenantId,
    "baseUrl": state.baseUrl,
    "sequenceCounter": state.sequenceCounter,
  }
  writePrivateFile(stateFilePath(), $node)

proc warnState(message: string) =
  ## A problem with keeping the file private that must not stop the command
  ## using the run: on stderr, so a caller parsing stdout is not disturbed.
  try:
    stderr.writeLine("Warning: " & message)
  except IOError:
    discard

proc loadState*(): CIRunState =
  ## Loads the active run state from disk.
  ## Raises ``CIStateError`` if no state file exists or it is corrupt.
  ##
  ## A file an older ``ct`` wrote is brought up to date first: narrowed to
  ## its owner, and rewritten without the copy of the token it may hold.
  let path = stateFilePath()
  if not fileExists(path):
    raise newException(CIStateError,
      "No active CI run. Start one with 'ct ci start' or attach with 'ct ci attach <runId>'.")
  try:
    discard narrowToOwnerOnly(path)
  except OSError as e:
    warnState("could not make the CI run state private: " & e.msg)
  var node: JsonNode
  try:
    let content = readFile(path)
    node = parseJson(content)
    result = CIRunState(
      runId: node["runId"].getStr(),
      tenantId: node["tenantId"].getStr(),
      baseUrl: node["baseUrl"].getStr(),
      sequenceCounter: node["sequenceCounter"].getInt(),
    )
  except JsonParsingError as e:
    raise newException(CIStateError,
      "Corrupt CI state file at " & path & ": " & e.msg)
  except KeyError as e:
    raise newException(CIStateError,
      "Missing field in CI state file at " & path & ": " & e.msg)
  if node.kind == JObject and node.hasKey(LegacyTokenKey):
    try:
      saveState(result)
    except OSError as e:
      warnState("could not remove the stored token copy from " & path &
                ": " & e.msg)

proc clearState*() =
  ## Removes the state file, ending the active run context.
  let path = stateFilePath()
  if fileExists(path):
    removeFile(path)
