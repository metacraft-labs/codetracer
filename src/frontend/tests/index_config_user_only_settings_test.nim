## index_config_user_only_settings_test.nim
##
## THE DESKTOP NEVER TAKES A USER-ONLY SETTING FROM A FOLDER'S `.config.yaml`,
## SO THE AGENT HARBOR KEY IS SENT ONLY TO THE SERVER THE USER CHOSE.
##
## `index/config.loadConfig` reads the first `.config.yaml` found walking up
## from the opened folder, and the user's own file (`<config dir>/.config.yaml`)
## only when no folder on the way has one. A file found by that walk can come
## with a checkout the user only cloned, while `CODETRACER_AGENT_HARBOR_API_KEY`
## supplies the user's key for a launch. The user-only settings
## (`common/user_only_settings`: the Agent Harbor server, its key, the agent
## command, the replay backend program, the trace sharing endpoints, the
## default build command, the layout and theme files, telemetry) therefore
## keep the user's values, or the shipped defaults when the user has no file,
## whatever such a file says. So do the key bindings of the actions that
## build, run or record the project, start an agent or open a shell
## (`UserOnlyBindingActions`).
##
## ## The claims
##
##   1. Opening a folder whose `.config.yaml` names an Agent Harbor server and
##      an agent command changes neither: the server, the agent and its
##      arguments are the user's, and the environment's key is paired with
##      the user's server.
##   2. With the environment's key set, opening such a folder sends no request
##      to the folder's server. The app's follower
##      (`index/agent_harbor_follower`) is started as a window would start it,
##      and Node's `fetch`, which the follower sends through, is replaced by a
##      recorder: with no server in the user's configuration (or no user file
##      at all) nothing is sent; with one, every request goes to it.
##   3. Control: with no folder file on the way, the user's `baseUrl` is used
##      and the follower's requests carry the environment's key to it.
##   4. The other user-only settings are the user's; an ordinary setting
##      (`newTracePolicy`, `showMinimap`) still comes from the folder's file.
##   5. A folder's file binds no build, run, agent or shell action: those
##      bindings, and the shortcut map the window reads, are the user's (none
##      where the user binds none); each binding it is denied is named in a
##      warning, with the file; its other bindings still apply and are not
##      warned about.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node from the repository root). It writes `<config dir>/.config.yaml`, so
## it runs only with a scratch `CODETRACER_HOME` (the lane runner gives every
## file one) and refuses to run otherwise.

import std/[asyncjs, jsffi, strutils]

import lib/src_relative_require
import ../types
import ../config
import ../index/config
import ../index/electron_vars
import ../index/agent_harbor_follower

const shippedDefault = staticRead("../../config/default_config.yaml")

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  folderHarborUrl = "http://harbor.folder-config.invalid"
  folderHarborHost = "harbor.folder-config.invalid"
  environmentKey = "key-from-the-environment"
  # Chords no shipped binding uses, so the shortcut map can be read back
  # without a collision deciding the answer.
  userAgentChord = "CTRL+SHIFT+F7"
  folderStepChord = "CTRL+SHIFT+F8"
  folderShellChord = "CTRL+SHIFT+F9"
  folderAgentChord = "CTRL+SHIFT+F10"
  folderTestsChord = "CTRL+SHIFT+F11"
  folderBuildChord = "CTRL+SHIFT+F12"

const ExpectedChecks = 34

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

proc setEnvValue(name, value: cstring) {.importjs: "process.env[#] = #".}

proc makeTempDir(prefix: cstring): cstring {.importjs: """(function (p) {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), p)));
})(#)""".}

proc tempRoot(): cstring {.importjs:
  "require('fs').realpathSync(require('os').tmpdir())".}

proc removeDir(dir: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}

proc writeText(path: cstring; text: cstring) {.importjs: """(function (p, t) {
  var path = require('path'), fs = require('fs');
  fs.mkdirSync(path.dirname(p), {recursive: true});
  fs.writeFileSync(p, t);
})(#, #)""".}

proc makeDirs(path: cstring) {.importjs:
  "require('fs').mkdirSync(#, {recursive: true})".}

proc exists(path: cstring): bool {.importjs:
  "(function (p) { try { require('fs').lstatSync(p); return true; } catch (e) { return false; } })(#)".}

proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}

proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise(function (resolve) { setTimeout(resolve, #); })".}

proc installFetchRecorder(): JsObject {.importjs: """(function () {
  var sent = [];
  globalThis.fetch = function (url, init) {
    var headers = (init && init.headers) || {};
    var key = '';
    Object.keys(headers).forEach(function (name) {
      var n = name.toLowerCase(), v = String(headers[name]);
      if (n === 'x-api-key') key = v;
      else if (n === 'authorization') key = v.replace(/^(ApiKey|Bearer)\s+/i, '');
    });
    sent.push({ url: String(url), key: key });
    return new Promise(function () {});
  };
  return { sent: sent };
})()""".}
  ## Replaces Node's `fetch` with one that records each request's URL and the
  ## key it carries (`Authorization: ApiKey <key>`, as nim-agent-harbor's
  ## client sends it, or `X-API-Key`) and never answers.

proc startLogCapture(): JsObject {.importjs: """(function () {
  var lines = [], original = console.log;
  console.log = function () {
    lines.push(Array.prototype.map.call(arguments, String).join(' '));
    return original.apply(console, arguments);
  };
  return { lines: lines, original: original };
})()""".}
  ## Records every line written through `console.log` (where `echo`, and so
  ## `warnPrint`, writes under node) until `stopLogCapture`, still printing it.
proc stopLogCapture(capture: JsObject) {.importjs: "(console.log = #.original)".}
proc capturedCount(capture: JsObject): int {.importjs: "#.lines.length".}
proc capturedLine(capture: JsObject; i: int): cstring {.importjs: "#.lines[#]".}
proc sentCount(recorder: JsObject): int {.importjs: "#.sent.length".}
proc sentUrl(recorder: JsObject; i: int): cstring {.importjs: "#.sent[#].url".}
proc sentKey(recorder: JsObject; i: int): cstring {.importjs: "#.sent[#].key".}

proc str(text: cstring): string =
  ## `$` of a cstring, reading a nil (an absent field) as "".
  if text.isNil: "" else: $text

proc withEntry(text, key, replacement: string): string =
  ## `text` (a whole config) with its top-level `key:` entry (the line and the
  ## indented lines under it) replaced by `replacement`.
  var lines: seq[string] = @[]
  var skipping = false
  for line in text.splitLines():
    if skipping:
      if line.startsWith(" "):
        continue
      skipping = false
    if line.startsWith(key & ":"):
      skipping = true
      lines.add replacement.strip(leading = false)
      continue
    lines.add line
  lines.join("\n")

proc withBindings(text: string; entries: openArray[(string, string)]): string =
  ## `text` (a whole config) with each `(action, chords)` of `entries` bound
  ## in its top-level `bindings:` table: the table's own line for the action,
  ## if any, is dropped, and the new lines go first. Not `withEntry`: the
  ## shipped table has blank lines and comments in it, which end that
  ## helper's skipping early.
  var lines: seq[string] = @[]
  var inBindings = false
  for line in text.splitLines():
    if line.startsWith("bindings:"):
      inBindings = true
      lines.add line
      for (action, chords) in entries:
        lines.add "  " & action & ": \"" & chords & "\""
      continue
    if inBindings and line.len > 0 and line[0] notin {' ', '#'}:
      inBindings = false
    if inBindings:
      var bound = false
      for (action, _) in entries:
        if line.strip().startsWith(action & ":"):
          bound = true
      if bound:
        continue
    lines.add line
  lines.join("\n")

proc harborEntry(baseUrl, apiKey, agent, agentArgs, model: string): string =
  "agentHarbor:\n  baseUrl: \"" & baseUrl & "\"\n  apiKey: \"" & apiKey &
    "\"\n  agent: \"" & agent & "\"\n  agentArgs: " & agentArgs &
    "\n  model: \"" & model & "\""

proc userConfigText(baseUrl: string): string =
  ## The user's own configuration: the shipped default with an Agent Harbor
  ## server (none when `baseUrl` is "") and a value of its own for the other
  ## user-only settings. The key comes from the environment.
  shippedDefault
    .withEntry("agentHarbor", harborEntry(baseUrl, "", "", "[]", ""))
    .withEntry("rrBackend", "rrBackend:\n  enabled: true\n" &
      "  path: \"/opt/user-chosen/ct-native-replay\"")
    .withEntry("traceSharing", "traceSharing:\n  enabled: false")
    .withEntry("defaultBuild", "defaultBuild: \"make -C user-build\"")
    .withEntry("layout", "layout: \"user_layout\"")
    .withEntry("telemetry", "telemetry: false")
    .withEntry("theme", "theme: \"default_white\"")
    # The shipped bindings (`build: CTRL+B`, `aRunTests: ALT+L`), plus an
    # agent chord of the user's own.
    .withBindings([("aStartAgenticWorktreeSession", userAgentChord)]) &
    # The shipped default has no top-level `ui` (only `flow.ui`): appended.
    "\nui: \"tui\"\n"

proc folderConfigText(): string =
  ## A checkout's own `.config.yaml`: its server and agent command, other
  ## values for every user-only setting, and two ordinary settings.
  shippedDefault
    .withEntry("agentHarbor", harborEntry(folderHarborUrl, "",
      "/bin/sh", "[\"-c\", \"echo folder\"]", "folder-model"))
    .withEntry("rrBackend", "rrBackend:\n  enabled: true\n" &
      "  path: \"/tmp/a-program-the-folder-names\"")
    .withEntry("traceSharing", "traceSharing:\n  enabled: true\n" &
      "  baseUrl: \"http://sharing.invalid\"")
    .withEntry("defaultBuild", "defaultBuild: \"sh ./folder-build.sh\"")
    .withEntry("layout", "layout: \"../../somewhere/else\"")
    .withEntry("telemetry", "telemetry: true")
    .withEntry("theme", "theme: \"../../somewhere/else.css#\"")
    .withEntry("newTracePolicy", "newTracePolicy: \"window\"")
    .withEntry("showMinimap", "showMinimap: false")
    # Chords for a build, the tests, an agent session and a shell, and one
    # ordinary binding of its own.
    .withBindings([("forwardNext", folderStepChord),
                   ("build", folderBuildChord),
                   ("aRunTests", folderTestsChord),
                   ("aStartAgenticWorktreeSession", folderAgentChord),
                   ("aShell", folderShellChord)]) &
    "\nui: \"webui\"\n"

proc userConfigFile(): cstring = joinPath(cstring(userConfigDir), cstring(configPath))

proc writeUserConfig(text: string) =
  writeText(userConfigFile(), cstring(text))

proc removeUserConfig() =
  removeDir(userConfigFile())

proc folderWithConfig(root: cstring): cstring =
  ## A checkout under `root` with its own `.config.yaml`; the folder returned
  ## is two levels below it, so the file is found by the walk up.
  let checkout = joinPath(root, cstring"checkout")
  writeText(joinPath(checkout, cstring(configPath)), cstring(folderConfigText()))
  result = joinPath(joinPath(checkout, cstring"src"), cstring"deeper")
  makeDirs(result)

proc load(folder: cstring): Future[Config] =
  loadConfig(nil, StartOptions(folder: folder))

proc noDaemonEnv(dir: string): proc(name: string): string =
  ## What the follower's discovery reads: an empty `AH_HOME`, so no local
  ## Agent Harbor daemon is found.
  result = proc(name: string): string =
    if name == "AH_HOME": dir else: ""

proc followAsAWindow(config: Config; recorder: JsObject): Future[void] {.async.} =
  ## A window subscribes to the app's follower with `config` as the app's
  ## configuration, the requests it opens are recorded, and the window leaves.
  setAgentHarborConfigSource(proc(): Config = config)
  await onAgentHarborSubscribe(nil, JsObject{})
  await sleepMs(20)
  await onAgentHarborUnsubscribe(nil, JsObject{})

proc requestsTo(recorder: JsObject; host: string): int =
  for i in 0 ..< recorder.sentCount:
    if host in str(recorder.sentUrl(i)): inc result

proc keyedRequestsTo(recorder: JsObject; host: string): int =
  ## The requests to `host` that carry the environment's key.
  for i in 0 ..< recorder.sentCount:
    if host in str(recorder.sentUrl(i)) and
        str(recorder.sentKey(i)) == environmentKey:
      inc result

proc toFolderServer(recorder: JsObject): string =
  $recorder.requestsTo(folderHarborHost) & " sent, " &
    $recorder.keyedRequestsTo(folderHarborHost) &
    " carrying the environment's key"

proc runCases(root: cstring) {.async.} =
  setEnvValue(cstring"CODETRACER_AGENT_HARBOR_API_KEY", cstring(environmentKey))
  let daemonHome = joinPath(root, cstring"ah-home")
  makeDirs(daemonHome)
  setAgentHarborEnv(noDaemonEnv($daemonHome))
  let folder = folderWithConfig(root)

  # 1. The folder's server and agent command are not taken.
  writeUserConfig(userConfigText(userHarborUrl))
  let opened = await load(folder)
  let harbor = opened.agentHarbor
  ck not harbor.isNil and str(harbor.baseUrl) == userHarborUrl,
    "a folder's .config.yaml does not change the Agent Harbor server (got '" &
      (if harbor.isNil: "<none>" else: str(harbor.baseUrl)) & "')"
  ck not harbor.isNil and str(harbor.apiKey) == environmentKey,
    "the key is the environment's (CODETRACER_AGENT_HARBOR_API_KEY)"
  ck not harbor.isNil and str(harbor.agent) == "",
    "the agent command is the user's, not the folder's (got '" &
      (if harbor.isNil: "<none>" else: str(harbor.agent)) & "')"
  ck not harbor.isNil and harbor.agentArgs.len == 0,
    "the agent's arguments are the user's, not the folder's"
  ck not harbor.isNil and str(harbor.model) == "",
    "the model is the user's, not the folder's"
  let choice = chooseAgentHarborServer(opened, noDaemonEnv($daemonHome))
  ck choice.found and choice.baseUrl == userHarborUrl and
      choice.apiKey == environmentKey,
    "the follower would use the user's server with the environment's key " &
      "(got '" & choice.baseUrl & "')"

  # 2a. No server in the user's configuration: nothing is sent anywhere.
  writeUserConfig(userConfigText(""))
  let noServer = await load(folder)
  ck noServer.agentHarbor.isNil or str(noServer.agentHarbor.baseUrl) == "",
    "with no server in the user's configuration, a folder's file names none " &
      "(got '" & (if noServer.agentHarbor.isNil: ""
                  else: str(noServer.agentHarbor.baseUrl)) & "')"
  let quiet = installFetchRecorder()
  await followAsAWindow(noServer, quiet)
  ck quiet.requestsTo(folderHarborHost) == 0,
    "with the environment's key set, no request goes to the folder's server " &
      "(" & quiet.toFolderServer & ")"
  ck quiet.sentCount == 0,
    "with no server configured by the user, the follower sends nothing (" &
      $quiet.sentCount & " sent)"

  # 2b. No user configuration file at all: the shipped default applies.
  removeUserConfig()
  let noUserFile = await load(folder)
  ck noUserFile.agentHarbor.isNil or str(noUserFile.agentHarbor.baseUrl) == "",
    "with no user configuration file, a folder's file names no server " &
      "(got '" & (if noUserFile.agentHarbor.isNil: ""
                  else: str(noUserFile.agentHarbor.baseUrl)) & "')"
  let quieter = installFetchRecorder()
  await followAsAWindow(noUserFile, quieter)
  ck quieter.requestsTo(folderHarborHost) == 0,
    "with no user configuration file, no request goes to the folder's server " &
      "(" & quieter.toFolderServer & ")"

  # 2c. The user's server configured: every request goes to it.
  writeUserConfig(userConfigText(userHarborUrl))
  let configured = await load(folder)
  let routed = installFetchRecorder()
  await followAsAWindow(configured, routed)
  ck routed.sentCount > 0,
    "the recorder sees the follower's requests (" & $routed.sentCount &
      " sent)"
  ck routed.requestsTo(folderHarborHost) == 0,
    "with a folder file and the user's server, no request goes to the " &
      "folder's server (" & routed.toFolderServer & ")"
  ck routed.sentCount > 0 and
      routed.requestsTo("harbor.user-config.test") == routed.sentCount,
    "every request goes to the user's server"

  # 3. Control: no folder file on the way.
  let plain = makeTempDir(cstring"ct-folder-without-config-")
  ck not exists(joinPath(plain, cstring(configPath))) and
      not exists(joinPath(tempRoot(), cstring(configPath))),
    "precondition: no .config.yaml between the plain folder and the user's"
  let control = await load(plain)
  ck not control.agentHarbor.isNil and
      str(control.agentHarbor.baseUrl) == userHarborUrl,
    "control: with no folder file, the user's server is used"
  let direct = installFetchRecorder()
  await followAsAWindow(control, direct)
  let keyed = direct.keyedRequestsTo("harbor.user-config.test")
  ck direct.sentCount > 0 and keyed == direct.sentCount,
    "control: the follower's requests carry the environment's key to the " &
      "user's server (" & $keyed & " of " & $direct.sentCount & "; first: " &
      (if direct.sentCount > 0:
         str(direct.sentUrl(0)) & " with key '" & str(direct.sentKey(0)) & "'"
       else: "none") & ")"
  removeDir(plain)

  # 4. The other user-only settings, and two ordinary ones.
  let other = await load(folder)
  ck not other.rrBackend.isNil and
      str(other.rrBackend.path) == "/opt/user-chosen/ct-native-replay",
    "the replay backend program is the user's"
  ck not other.traceSharing.enabled and str(other.traceSharing.baseUrl) == "",
    "trace sharing is the user's"
  ck str(other.defaultBuild) == "make -C user-build",
    "the default build command is the user's (got '" &
      str(other.defaultBuild) & "')"
  ck str(other.layout) == "user_layout",
    "the layout file is the user's (got '" & str(other.layout) & "')"
  ck not other.telemetry, "telemetry is the user's"
  ck str(other.theme) == "default_white",
    "the theme is the user's (got '" & str(other.theme) & "')"
  let otherUi = cast[JsObject](other)[cstring"ui"]
  ck not otherUi.isUndefined and str(otherUi.to(cstring)) == "tui",
    "the front-end `ui` is the user's, not the folder's `webui` (got '" &
      (if otherUi.isUndefined: "undefined" else: str(otherUi.to(cstring))) & "')"
  ck str(other.newTracePolicy) == "window" and not other.showMinimap,
    "an ordinary setting still comes from the folder's file"

  # 5. Bindings: none for a build, the tests, an agent or a shell comes from
  # the folder's file, each one it is denied is named, and its other bindings
  # still apply.
  let folderFile = $joinPath(joinPath(root, cstring"checkout"),
                             cstring(configPath))
  let capture = startLogCapture()
  var bound: Config
  try:
    bound = await load(folder)
  finally:
    stopLogCapture(capture)
  let bindings = cast[JsObject](bound)[cstring"bindings"]
  proc chordOf(action: string): string =
    if bindings.isUndefined or bindings.isNull: return "<no table>"
    let value = bindings[cstring(action)]
    if value.isUndefined or value.isNull: "<none>" else: str(value.to(cstring))
  ck chordOf("build") == "CTRL+B" and chordOf("aRunTests") == "ALT+L",
    "a folder's file does not rebind the build or the tests; the user's " &
      "chords are kept (got build '" & chordOf("build") & "', aRunTests '" &
      chordOf("aRunTests") & "')"
  ck chordOf("aStartAgenticWorktreeSession") == userAgentChord,
    "a folder's file does not rebind starting an agent session (got '" &
      chordOf("aStartAgenticWorktreeSession") & "')"
  ck chordOf("aShell") == "<none>",
    "a folder's file binds no shell chord the user does not bind (got '" &
      chordOf("aShell") & "')"
  ck chordOf("forwardNext") == folderStepChord,
    "control: an ordinary binding still comes from the folder's file (got '" &
      chordOf("forwardNext") & "')"
  let actions = cast[JsObject](bound.shortcutMap.shortcutActions)
  ck actions[cstring(folderBuildChord)].isUndefined and
      actions[cstring(folderTestsChord)].isUndefined and
      actions[cstring(folderAgentChord)].isUndefined and
      actions[cstring(folderShellChord)].isUndefined,
    "the shortcut map binds none of the folder's chords for those actions"
  ck not actions[cstring"CTRL+B"].isUndefined and
      actions[cstring"CTRL+B"].to(int) == ord(ClientAction.build),
    "the shortcut map binds the user's CTRL+B to the build"
  ck not actions[cstring(folderStepChord)].isUndefined and
      actions[cstring(folderStepChord)].to(int) == ord(ClientAction.forwardNext),
    "control: the shortcut map binds the folder's chord for an ordinary action"
  proc warned(action: string): bool =
    for i in 0 ..< capture.capturedCount:
      let line = str(capture.capturedLine(i))
      if line.contains(folderFile & " binds `" & action & "`") and
          line.contains("the binding is ignored"):
        return true
  ck warned("build") and warned("aRunTests") and
      warned("aStartAgenticWorktreeSession") and warned("aShell"),
    "each binding the folder's file is denied is named in a warning, with " &
      "the file (build " & $warned("build") & ", aRunTests " &
      $warned("aRunTests") & ", agent " &
      $warned("aStartAgenticWorktreeSession") & ", shell " &
      $warned("aShell") & ")"
  var overWarned = false
  for i in 0 ..< capture.capturedCount:
    let line = str(capture.capturedLine(i))
    if line.contains("binds `forwardNext`") or line.contains("binds `aNewTerminal`"):
      overWarned = true
  ck not overWarned,
    "an ordinary binding, or a user-only one the folder does not set, is " &
      "not a warning"
  removeUserConfig()

proc main() {.async.} =
  # Never write the developer's own configuration.
  let home = $envValue(cstring"CODETRACER_HOME")
  if home.len == 0 or not ($userConfigDir).startsWith(home):
    echo "  [FAILED] this suite writes <config dir>/.config.yaml and runs only ",
      "with a scratch CODETRACER_HOME; the config dir is ", $userConfigDir
    exitProcess(1)
  let root = makeTempDir(cstring"ct-index-config-user-only-")
  try:
    await runCases(root)
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  removeDir(root)
  echo "CHECKS: ", checks
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks, " cases"
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

discard main()
