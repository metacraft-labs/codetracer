## credential_destination_test.nim
##
## Where each command that sends credentials sends them. The rule
## (`service_origin`) is the same for all of them: the configured service, or
## one the user allowed in their own `remote.config`
## (`CodeTracer-Allowed-Remote-Urls`), and nothing else. Every suite runs the
## command against three stand-ins of the sharing service
## (`test_support/fake_sharing_service`), which record every request they
## receive:
##
## * `configured` — `CODETRACER_REMOTE_BASE_URL`, the service the sign-in
##   stored in `remote.config` belongs to;
## * `allowed` — listed in the user's `remote.config`;
## * `other` — a service the user never configured or allowed.
##
## For each command: a `--base-url` naming `other` is refused, with a message
## naming it and how to allow it, and `other` receives nothing; the configured
## service works; an allowed service works. A checkout's `.config.yaml` does
## not choose where the sign-in goes (`ct upload`), and the address it gives
## the shared-trace delete is used only for the configured service.
##
## `ct activate`, `ct check-license`, `ct login` and `ct upload` are run as
## they run from the command line — they end the process — by starting this
## test program again with `CT_CREDENTIAL_PROBE` naming the command
## (`runProbe`). The upload senders and the delete are library calls and run
## in-process. `ct ci` and the rule itself are in `service_origin_test.nim`.
##
## Lane: `mcr-enrichment-units` (discovered by `src/ct/online_sharing/*_test.nim`).

import std/[options, os, osproc, posix, streams, strtabs, strutils, unittest]
import ../../common/[config, lang, paths, types]
import ../utilities/types
import remote_config, upload, activate_command, check_license_command,
  remote, delete
import test_support/fake_sharing_service

const
  ProbeVar = "CT_CREDENTIAL_PROBE"
  ProbeBaseVar = "CT_CREDENTIAL_PROBE_BASE"
  ProbeDatasetVar = "CT_CREDENTIAL_PROBE_DATASET"
  AllowListKey = "CodeTracer-Allowed-Remote-Urls"
  StoredToken = "stored-sign-in-for-the-configured-service"
  ControlId = "control-id-of-the-shared-copy"
  RecordingId = "0194a000-3333-7abc-8def-000000000003"
  ShippedConfig = currentSourcePath().parentDir.parentDir.parentDir /
    "config" / "default_config.yaml"

proc optionalBase(base: string): Option[string] =
  if base.len > 0: some(base) else: none(string)

# The command, run as `ct` runs it, when this program was started as a probe.
let probe = getEnv(ProbeVar)
if probe.len > 0:
  let base = getEnv(ProbeBaseVar)
  case probe
  of "activate":
    activateCommand(initRemoteConfig(), "", base)
  of "check-license":
    checkLicenseCommand(initRemoteConfig(), "", base)
  of "login":
    loginCommand(none(string), optionalBase(base))
  of "upload":
    uploadCommand(none(string), none(string), none(string), false,
      none(string), none(string), optionalBase(base),
      artifactPath = some(getEnv(ProbeDatasetVar)),
      artifactKind = some("review-dataset"))
  else:
    echo "unknown probe: " & probe
    quit(2)
  quit(0)

proc runProbe(command: string, base = "", workDir = "",
    dataset = ""): tuple[output: string, exitCode: int] =
  ## Run `command` in a new process, the way `ct` runs it, with this
  ## process's environment (the scratch `CODETRACER_HOME`, the configured
  ## service). Ended after a minute if it has not finished.
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env[ProbeVar] = command
  env[ProbeBaseVar] = base
  env[ProbeDatasetVar] = dataset
  let child = startProcess(getAppFilename(),
    workingDir = (if workDir.len > 0: workDir else: getTempDir()),
    env = env, options = {poStdErrToStdOut})
  var waited = 0
  while child.running and waited < 60_000:
    sleep(20)
    waited += 20
  if child.running:
    child.kill()
  let code = child.waitForExit()
  let output = child.outputStream.readAll()
  child.close()
  (output, code)

proc captureOutput(action: proc ()): string =
  ## What `action` writes to standard output.
  let path = codetracerTmpPath / "captured-output.txt"
  createDir(codetracerTmpPath)
  flushFile(stdout)
  let saved = dup(STDOUT_FILENO)
  let file = posix.open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
  discard dup2(file, STDOUT_FILENO)
  discard posix.close(file)
  try:
    action()
  finally:
    flushFile(stdout)
    discard dup2(saved, STDOUT_FILENO)
    discard posix.close(saved)
  readFile(path)

proc writeCheckoutConfig(dir, traceSharingBaseUrl: string) =
  ## A checkout with its own `.config.yaml`: the shipped one, with the
  ## sharing section naming `traceSharingBaseUrl`.
  createDir(dir)
  let shipped = readFile(ShippedConfig)
  let section = "traceSharing:\n  enabled: true\n"
  doAssert section in shipped, "the shipped config's sharing section moved"
  writeFile(dir / ".config.yaml", shipped.replace(section,
    section & "  baseUrl: " & traceSharingBaseUrl & "\n" &
    "  deleteApi: " & FakeDeleteApi & "\n"))

proc reviewDataset(dir: string): string =
  ## A `ct review collect` output directory with the facts it must name.
  createDir(dir)
  writeFile(dir / "review.json", """{"commitSha": "0123456789abcdef0123456789abcdef01234567",
    "baseCommitSha": "89abcdef0123456789abcdef0123456789abcdef",
    "files": [], "recordings": []}""")
  dir

proc recording(dir: string, sliced = false): Trace =
  ## A recorded trace folder, optionally with its slices.
  createDir(dir)
  writeFile(dir / "trace_metadata.json", "{}")
  if sliced:
    createDir(dir / "trace_slices")
    writeFile(dir / "trace_slices" / "slice_0000.ct", "slice bytes")
  Trace(recordingId: RecordingId, program: "program", outputFolder: dir,
    lang: LangPythonDb)

let scratch = codetracerTmpPath / "credential-destination"
createDir(scratch)
var configured = startFakeSharingService("payload")
var allowed = startFakeSharingService("payload")
var other = startFakeSharingService("payload")
putEnv("CODETRACER_REMOTE_BASE_URL", configured.baseUrl)
let userConfig = initRemoteConfig()
userConfig.saveConfigValue(BearerTokenKey, StoredToken)
userConfig.saveConfigValue(AllowListKey, allowed.baseUrl)
# The user's own `.config.yaml`, for the commands that read one when the
# working directory has none.
createDir(userConfigDir)
writeFile(userConfigDir / configPath, readFile(ShippedConfig))

proc clearAll() =
  configured.clearRequests()
  allowed.clearRequests()
  other.clearRequests()

proc refusalNamesOther(text: string): bool =
  ## The refusal names the service and how to allow it.
  other.baseUrl in text and (AllowListKey & "=" & other.baseUrl) in text

suite "ct activate sends the sign-in only to the configured or an allowed service":
  setup:
    clearAll()
    removeFile(userConfig.configDir / "license.dat")

  test "a --base-url naming another service is refused, and it receives nothing":
    let run = runProbe("activate", other.baseUrl)
    checkpoint run.output
    checkpoint "other received:\n" & describe(other.requests)
    check run.exitCode == 1
    check refusalNamesOther(run.output)
    check other.requestsCarrying(StoredToken).len == 0
    check other.requests.len == 0
    check not fileExists(userConfig.configDir / "license.dat")

  test "the configured service activates the license":
    let run = runProbe("activate")
    checkpoint run.output
    check run.exitCode == 0
    check configured.requestsCarrying(StoredToken).len == 1
    check readFile(userConfig.configDir / "license.dat") == FakeLicenseBlob

  test "an allowed service activates the license":
    let run = runProbe("activate", allowed.baseUrl)
    checkpoint run.output
    check run.exitCode == 0
    check allowed.requestsCarrying(StoredToken).len == 1
    check configured.requests.len == 0

suite "ct check-license sends the sign-in only to the configured or an allowed service":
  setup:
    clearAll()

  test "a --base-url naming another service is refused, and it receives nothing":
    let run = runProbe("check-license", other.baseUrl)
    checkpoint run.output
    checkpoint "other received:\n" & describe(other.requests)
    check run.exitCode == 1
    check refusalNamesOther(run.output)
    check other.requestsCarrying(StoredToken).len == 0
    check other.requests.len == 0

  test "the configured service answers":
    let run = runProbe("check-license")
    checkpoint run.output
    check run.exitCode == 0
    check ("License status: " & FakeLicenseTier) in run.output
    check configured.requestsCarrying(StoredToken).len == 1

  test "an allowed service answers":
    let run = runProbe("check-license", allowed.baseUrl)
    checkpoint run.output
    check run.exitCode == 0
    check allowed.requestsCarrying(StoredToken).len == 1

suite "ct login opens a sign-in page only on the configured or an allowed service":
  setup:
    clearAll()

  test "a --base-url naming another service is refused before anything is opened":
    let before = userConfig.readConfigValue(BearerTokenKey)
    let run = runProbe("login", other.baseUrl)
    checkpoint run.output
    check run.exitCode == 1
    check refusalNamesOther(run.output)
    check other.requests.len == 0
    check userConfig.readConfigValue(BearerTokenKey) == before

suite "ct upload sends the sign-in only to the configured or an allowed service":
  setup:
    clearAll()

  test "a --base-url naming another service is refused, and it receives nothing":
    let run = runProbe("upload", other.baseUrl,
      dataset = reviewDataset(scratch / "dataset-cli-other"))
    checkpoint run.output
    checkpoint "other received:\n" & describe(other.requests)
    check run.exitCode == 1
    check refusalNamesOther(run.output)
    check other.requestsCarrying(StoredToken).len == 0
    check other.requests.len == 0

  test "a checkout's .config.yaml does not choose where the sign-in goes":
    let checkout = scratch / "checkout-upload"
    writeCheckoutConfig(checkout, other.baseUrl)
    let run = runProbe("upload", workDir = checkout,
      dataset = reviewDataset(scratch / "dataset-cli-checkout"))
    checkpoint run.output
    checkpoint "configured received:\n" & describe(configured.requests)
    check run.exitCode == 0
    check configured.requestsCarrying(StoredToken).len >= 3
    check other.requests.len == 0

  test "each upload path refuses another service before sending anything":
    var results: seq[UploadedInfo]
    let output = captureOutput(proc () =
      results.add uploadReviewDataset(reviewDataset(scratch / "dataset-other"),
        none(string), baseUrl = some(other.baseUrl))
      results.add uploadTrace(recording(scratch / "recording-other"),
        none(string), baseUrl = some(other.baseUrl), noPortable = true)
      results.add uploadSplitTrace(
        recording(scratch / "sliced-other", sliced = true),
        scratch / "sliced-other" / "trace_slices", none(string),
        baseUrl = some(other.baseUrl)))
    checkpoint output
    checkpoint "other received:\n" & describe(other.requests)
    for uploaded in results:
      check uploaded.exitCode == 1
    check output.count(AllowListKey & "=" & other.baseUrl) == 3
    check other.requests.len == 0

  test "each upload path stores on the configured service":
    var results: seq[UploadedInfo]
    let output = captureOutput(proc () =
      results.add uploadReviewDataset(
        reviewDataset(scratch / "dataset-configured"), none(string))
      results.add uploadTrace(recording(scratch / "recording-configured"),
        none(string), noPortable = true)
      results.add uploadSplitTrace(
        recording(scratch / "sliced-configured", sliced = true),
        scratch / "sliced-configured" / "trace_slices", none(string)))
    checkpoint output
    for uploaded in results:
      check uploaded.exitCode == 0
      check uploaded.shareUrl.startsWith(configured.baseUrl & "/")
    check configured.requestsCarrying(StoredToken).len >= 9
    check other.requests.len == 0

  test "each upload path stores on an allowed service":
    var results: seq[UploadedInfo]
    let output = captureOutput(proc () =
      results.add uploadReviewDataset(
        reviewDataset(scratch / "dataset-allowed"), none(string),
        baseUrl = some(allowed.baseUrl))
      results.add uploadTrace(recording(scratch / "recording-allowed"),
        none(string), baseUrl = some(allowed.baseUrl), noPortable = true)
      results.add uploadSplitTrace(
        recording(scratch / "sliced-allowed", sliced = true),
        scratch / "sliced-allowed" / "trace_slices", none(string),
        baseUrl = some(allowed.baseUrl)))
    checkpoint output
    for uploaded in results:
      check uploaded.exitCode == 0
      check uploaded.shareUrl.startsWith(allowed.baseUrl & "/")
    check allowed.requestsCarrying(StoredToken).len >= 9
    check configured.requests.len == 0

suite "deleting a shared trace sends its control id only to the configured or an allowed service":
  setup:
    clearAll()

  test "a checkout's .config.yaml naming another service is refused, and it receives nothing":
    let checkout = scratch / "checkout-delete-other"
    writeCheckoutConfig(checkout, other.baseUrl)
    let conf = loadConfig(folder = checkout, inTest = false)
    check conf.traceSharing.baseUrl == other.baseUrl
    var refusal = ""
    try:
      deleteRemoteFile(RecordingId, ControlId, conf)
    except CatchableError as e:
      refusal = e.msg
    checkpoint "refusal: " & refusal
    checkpoint "other received:\n" & describe(other.requests)
    check refusalNamesOther(refusal)
    check other.requestsCarrying(ControlId).len == 0
    check other.requests.len == 0

  test "the configured service named there receives the delete":
    let checkout = scratch / "checkout-delete-configured"
    writeCheckoutConfig(checkout, configured.baseUrl)
    let conf = loadConfig(folder = checkout, inTest = false)
    deleteRemoteFile(RecordingId, ControlId, conf)
    check configured.requestsCarrying(ControlId).len == 1

  test "an allowed service named there receives the delete":
    let checkout = scratch / "checkout-delete-allowed"
    writeCheckoutConfig(checkout, allowed.baseUrl)
    let conf = loadConfig(folder = checkout, inTest = false)
    deleteRemoteFile(RecordingId, ControlId, conf)
    check allowed.requestsCarrying(ControlId).len == 1

delEnv("CODETRACER_REMOTE_BASE_URL")
configured.stop()
allowed.stop()
other.stop()
