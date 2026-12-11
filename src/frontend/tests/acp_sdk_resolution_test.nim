## acp_sdk_resolution_test.nim
##
## THE MAIN PROCESS LOADS `@agentclientprotocol/sdk` FROM CODETRACER'S OWN
## INSTALL, NEVER FROM THE FOLDER IT WAS STARTED IN.
##
## `ct/acp/acp.nim` loads the ACP SDK when the main process starts. `ct` is
## started from inside whatever checkout the user is looking at, so a
## `node_modules/@agentclientprotocol/sdk` (or
## `node-packages/node_modules/@agentclientprotocol/sdk`) in the working
## folder is that checkout's code: loading it would run it in the main
## process. The SDK must come from where CodeTracer is installed (the
## `node_modules` beside or above its own files, or the `NODE_PATH` the
## launchers set to the install's `node_modules`), and from nowhere else.
##
## ## The claims
##
## Each case starts the main-process module in a CHILD node process: this
## suite's own compiled file, copied into a scratch "install" directory, run
## with its working folder set to a folder that ships a planted
## `@agentclientprotocol/sdk` in both of the places above. The planted
## package writes a marker file when it is loaded.
##
##   1. No SDK in the install: the planted package is not loaded; the SDK is
##      reported unavailable (`__acpSdkReady` resolves `false`, with a
##      reason) and the main process still starts.
##   2. The SDK beside the install: the planted package is not loaded, and the
##      real SDK works: a `ClientSideConnection` completes an `initialize`
##      round trip with an `AgentSideConnection` over the module's own
##      bindings.
##   3. The same on a runtime that cannot `require()` an ES module
##      (`--no-experimental-require-module`; the SDK is `"type": "module"`):
##      the SDK arrives through `import()` of the install's own file, and the
##      planted package is still not loaded.
##   4. The SDK only on `NODE_PATH` (the launchers' layout): the real SDK
##      loads and works, and the planted package is not loaded.
##
## Two preconditions keep the cases honest: the planted package does load and
## write its marker when it is required from the working folder, and
## `--no-experimental-require-module` does make `require()` of the SDK fail
## with `ERR_REQUIRE_ESM` on the node running the suite.
##
## Lane: `main-process` (`nim js -d:ctIndex -d:server`, run under node from
## the repository root, with the dev shell's `NODE_PATH`). The real SDK is
## found the way this file finds any package (its own location, then
## `NODE_PATH`). Writes only under `mkdtemp` directories, which it removes.

import std/[asyncjs, jsffi]

import ../../ct/acp/acp

const ExpectedChecks = 11

# The package's scope and name, as JavaScript constants: an `importjs`
# pattern reads `@` as "the remaining arguments", so the patterns below
# refer to these instead of spelling the name.
{.emit: """
const __probeSdkScope = '@agentclientprotocol';
const __probeSdkName = __probeSdkScope + '/sdk';
""".}

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}

proc envValue(name: cstring): cstring {.importjs: "(process.env[#] || '')".}

proc str(s: cstring): string = $s

# ---------------------------------------------------------------------------
# The probe: what a child process reports about the SDK it loaded.
# ---------------------------------------------------------------------------

proc sdkReadyOrTrue(): Future[bool] {.importjs:
  "(typeof __acpSdkReady !== 'undefined' ? __acpSdkReady : Promise.resolve(true))".}
  ## The loader's readiness promise (`acp.acpSdkReady`), read through the
  ## global so the probe also runs against a loader that has none, which
  ## loads synchronously.

proc sdkLoadErrorText(): cstring {.importjs: """(
  (typeof __acpSdkLoadError !== 'undefined' && __acpSdkLoadError !== null)
    ? String(__acpSdkLoadError.message || __acpSdkLoadError) : '')""".}

proc newPipe(): JsObject {.importjs: "(new TransformStream())".}
proc writableOf(pipe: JsObject): JsObject {.importjs: "#.writable".}
proc readableOf(pipe: JsObject): JsObject {.importjs: "#.readable".}

proc probeAgent(): js {.importjs: """((conn) => ({
  initialize: async (params) => ({
    protocolVersion: params.protocolVersion,
    agentCapabilities: { loadSession: false },
    authMethods: [],
  }),
  newSession: async () => ({ sessionId: 'probe-session' }),
  authenticate: async () => ({}),
  prompt: async () => ({ stopReason: 'end_turn' }),
  cancel: async () => {},
}))""".}
  ## The agent end of the round trip: answers `initialize` with the version
  ## it was asked for.

proc probeClient(): js {.importjs: """((agent) => ({
  requestPermission: async () => ({ outcome: { outcome: 'cancelled' } }),
  sessionUpdate: async () => {},
  writeTextFile: async () => ({}),
  readTextFile: async () => ({ content: '' }),
}))""".}

proc initializeParams(): JsObject {.importjs:
  "({ protocolVersion: __acpSdk.PROTOCOL_VERSION, clientCapabilities: {} })".}

proc withTimeout(request: Future[JsObject]; ms: int): Future[JsObject] {.importjs:
  "Promise.race([#, new Promise((_, reject) => setTimeout(() => reject(new Error('no answer in time')), #))])".}

proc initializeRoundTrip(): Future[cstring] {.async.} =
  ## Runs `initialize` from a `ClientSideConnection` to an
  ## `AgentSideConnection`, connected by two in-memory byte pipes, through the
  ## module's own bindings (`ndJsonStream`, `newClientSideConnection`,
  ## `newAgentSideConnection`). Empty when the agent's answer came back with
  ## the protocol version asked for; else what went wrong.
  try:
    let toAgent = newPipe()
    let toClient = newPipe()
    discard newAgentSideConnection(probeAgent(),
      ndJsonStream(writableOf(toClient), readableOf(toAgent)))
    let client = newClientSideConnection(probeClient(),
      ndJsonStream(writableOf(toAgent), readableOf(toClient)))
    let response = await withTimeout(client.initialize(initializeParams()), 10_000)
    if response.isNil or response["protocolVersion"].to(int) != PROTOCOL_VERSION:
      return cstring"the agent's answer does not carry the protocol version asked for"
    return cstring""
  except:
    return cstring("the round trip failed: " & getCurrentExceptionMsg())

proc writeProbeResult(file: cstring; ready: bool; protocolVersion: int;
    roundTrip, loadError: cstring) {.importjs: """(function (file, ready, pv, rt, err) {
  require('fs').writeFileSync(file, JSON.stringify(
    { ready: ready, protocolVersion: pv, roundTrip: rt, loadError: err }));
})(#, #, #, #, #)""".}

proc runProbe(outFile: cstring) {.async.} =
  let ready = await sdkReadyOrTrue()
  var roundTrip = cstring"not attempted: the SDK is unavailable"
  if ready:
    roundTrip = await initializeRoundTrip()
  writeProbeResult(outFile, ready, PROTOCOL_VERSION, roundTrip, sdkLoadErrorText())

# ---------------------------------------------------------------------------
# The parent: the planted working folder, the scratch installs, the cases.
# ---------------------------------------------------------------------------

proc makeTempDir(prefix: cstring): cstring {.importjs: """(function (p) {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), p)));
})(#)""".}

proc removeDir(dir: cstring) {.importjs:
  "require('fs').rmSync(#, { recursive: true, force: true })".}

proc exists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}

proc removeFile(path: cstring) {.importjs: "require('fs').rmSync(#, { force: true })".}

proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}

proc plantPackage(workingFolder, marker: cstring) {.importjs: """(function (root, marker) {
  // A CommonJS package named like the SDK, in both places the main process
  // used to look in the working folder. Loading it appends the file that was
  // loaded to `marker`, and it answers with a protocol version no real SDK
  // has.
  var fs = require('fs'), path = require('path');
  var places = [
    path.join(root, 'node_modules', __probeSdkScope, 'sdk'),
    path.join(root, 'node-packages', 'node_modules', __probeSdkScope, 'sdk'),
  ];
  for (var i = 0; i < places.length; i++) {
    fs.mkdirSync(places[i], { recursive: true });
    fs.writeFileSync(path.join(places[i], 'package.json'), JSON.stringify(
      { name: __probeSdkName, version: '99.0.0', main: 'index.js' }));
    fs.writeFileSync(path.join(places[i], 'index.js'),
      "require('fs').appendFileSync(" + JSON.stringify(marker) + ", __filename + '\\n');\n" +
      "module.exports = { PROTOCOL_VERSION: 4242, ndJsonStream: function () { return {}; } };\n");
  }
})(#, #)""".}

proc realSdkFile(): cstring {.importjs: """(function () {
  try { return require.resolve(__probeSdkName); } catch (e) { return ''; }
})()""".}
  ## The SDK's entry file, found the way this file finds any package: from
  ## its own location upwards, then `NODE_PATH`.

proc nodeModulesOf(file: cstring): cstring {.importjs: """(function (file) {
  var path = require('path');
  var marker = path.sep + 'node_modules' + path.sep;
  var at = file.lastIndexOf(marker + __probeSdkScope + path.sep);
  return at < 0 ? '' : file.slice(0, at + marker.length - 1);
})(#)""".}
  ## The `node_modules` folder that holds `file`'s package (and, beside it,
  ## the SDK's own dependencies).

proc makeInstall(prefix, nodeModules: cstring): cstring {.importjs: """(function (prefix, nodeModules) {
  // A scratch "install": this suite's own compiled file as `index.js`, and,
  // when `nodeModules` is given, a `node_modules` beside it that is the real
  // one (a link), the way a packaged app carries its dependencies.
  var os = require('os'), path = require('path'), fs = require('fs');
  var dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  fs.copyFileSync(process.argv[1], path.join(dir, 'index.js'));
  if (nodeModules.length > 0) {
    fs.symlinkSync(nodeModules, path.join(dir, 'node_modules'), 'dir');
  }
  return dir;
})(#, #)""".}

type ProbeRun = object
  ok: bool            ## the child wrote its report
  ready: bool
  protocolVersion: int
  roundTrip: string
  loadError: string
  output: string      ## the child's status, stdout and stderr, for a failure

proc spawnProbe(install, workingFolder, nodePath, flag, outFile: cstring): JsObject {.importjs: """(function (install, cwd, nodePath, flag, outFile) {
  var cp = require('child_process'), path = require('path'), fs = require('fs');
  var env = Object.assign({}, process.env,
    { NODE_PATH: nodePath, CT_ACP_SDK_PROBE_OUT: outFile });
  var args = flag.length > 0 ? [flag] : [];
  args.push(path.join(install, 'index.js'));
  var run = cp.spawnSync(process.execPath, args,
    { cwd: cwd, env: env, encoding: 'utf8', timeout: 60000 });
  var report = null;
  try { report = JSON.parse(fs.readFileSync(outFile, 'utf8')); } catch (e) {}
  return {
    report: report,
    output: 'status ' + run.status + (run.error ? ' (' + run.error.message + ')' : '') +
      '; stdout: ' + (run.stdout || '').trim() + '; stderr: ' + (run.stderr || '').trim(),
  };
})(#, #, #, #, #)""".}

proc probe(install, workingFolder, nodePath, flag: cstring): ProbeRun =
  let outFile = joinPath(workingFolder, cstring"probe-report.json")
  removeFile(outFile)
  let run = spawnProbe(install, workingFolder, nodePath, flag, outFile)
  result.output = $run["output"].to(cstring)
  let report = run["report"]
  if report.isNil or report.isUndefined:
    return
  result.ok = true
  result.ready = report["ready"].to(bool)
  result.protocolVersion = report["protocolVersion"].to(int)
  result.roundTrip = $report["roundTrip"].to(cstring)
  result.loadError = $report["loadError"].to(cstring)
  removeFile(outFile)

proc requireFromWorkingFolder(workingFolder: cstring): int {.importjs: """(function (cwd) {
  var cp = require('child_process');
  return cp.spawnSync(process.execPath, ['-e',
    'require(require("path").join(process.cwd(), "node_modules", ' +
      JSON.stringify(__probeSdkScope) + ', "sdk"))'],
    { cwd: cwd, encoding: 'utf8', timeout: 60000 }).status;
})(#)""".}

proc requireErrorCodeWithout(flag, file: cstring): cstring {.importjs: """(function (flag, file) {
  var cp = require('child_process');
  var run = cp.spawnSync(process.execPath, [flag, '-e',
    'try { require(' + JSON.stringify(file) + '); console.log("loaded"); }' +
    ' catch (e) { console.log(e.code || e.message); }'],
    { encoding: 'utf8', timeout: 60000 });
  return run.status === 0 ? (run.stdout || '').trim()
    : 'node refused the flag: ' + (run.stderr || '').trim();
})(#, #)""".}

proc describe(run: ProbeRun): string =
  if not run.ok: return "no report from the child: " & run.output
  "ready " & $run.ready & ", protocol version " & $run.protocolVersion &
    ", round trip '" & run.roundTrip & "', load error '" & run.loadError & "'"

proc checkCase(name: string; run: ProbeRun; marker: cstring; expectSdk: bool) =
  ck not exists(marker),
    name & ": the working folder's @agentclientprotocol/sdk is not loaded (" &
      describe(run) & ")"
  removeFile(marker)
  if expectSdk:
    ck run.ok and run.ready and run.protocolVersion == 1 and run.roundTrip.len == 0,
      name & ": the install's SDK loads and completes an initialize round trip (" &
        describe(run) & ")"
  else:
    ck run.ok and not run.ready and run.protocolVersion == 0 and run.loadError.len > 0,
      name & ": the SDK is reported unavailable, with a reason, and the main " &
        "process still starts (" & describe(run) & ")"

const NoRequireEsm = cstring"--no-experimental-require-module"

proc runCases() =
  let sdkFile = realSdkFile()
  let realModules = nodeModulesOf(sdkFile)
  ck realModules.len > 0,
    "the lane can see the SDK (NODE_PATH or the checkout's node_modules); found '" &
      str(sdkFile) & "'"
  if realModules.len == 0:
    return

  let workingFolder = makeTempDir(cstring"ct-acp-working-folder-")
  let marker = joinPath(workingFolder, cstring"PLANTED-SDK-LOADED")
  plantPackage(workingFolder, marker)
  let bare = makeInstall(cstring"ct-acp-install-bare-", cstring"")
  let packaged = makeInstall(cstring"ct-acp-install-packaged-", realModules)

  # Preconditions: the plant is a working package that leaves its mark, and
  # the flag case 3 uses really takes `require(esm)` away.
  let status = requireFromWorkingFolder(workingFolder)
  ck status == 0 and exists(marker),
    "precondition: the planted package loads from the working folder and " &
      "writes its marker (status " & $status & ")"
  removeFile(marker)
  let code = requireErrorCodeWithout(NoRequireEsm, sdkFile)
  ck code == cstring"ERR_REQUIRE_ESM",
    "precondition: with " & $NoRequireEsm & " require() of the SDK fails " &
      "with ERR_REQUIRE_ESM (got '" & str(code) & "')"

  checkCase("no SDK in the install",
    probe(bare, workingFolder, cstring"", cstring""), marker, expectSdk = false)
  checkCase("the SDK beside the install",
    probe(packaged, workingFolder, cstring"", cstring""), marker, expectSdk = true)
  checkCase("the SDK beside the install, no require(esm)",
    probe(packaged, workingFolder, cstring"", NoRequireEsm), marker, expectSdk = true)
  checkCase("the SDK on NODE_PATH",
    probe(bare, workingFolder, realModules, cstring""), marker, expectSdk = true)

  removeDir(workingFolder)
  removeDir(bare)
  removeDir(packaged)

proc main() {.async.} =
  let probeOut = envValue(cstring"CT_ACP_SDK_PROBE_OUT")
  if probeOut.len > 0:
    # A child started by `probe`: report and leave.
    await runProbe(probeOut)
    exitProcess(0)
  try:
    runCases()
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  echo "CHECKS: ", checks
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks, " cases"
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

discard main()
