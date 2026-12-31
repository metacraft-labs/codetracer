import
  std / [ async, jsffi, strutils, asyncjs, strformat, tables],
  ../../lib/[ jslib ],
  ../../../common/ct_logging,
  ../../../ct/acp/acp,
  ../../../frontend/index/electron_vars,
  ../served_client,
  ../../viewmodel/agent_ui_mcp_config,
  ./ui_mcp_bridge

from ../../viewmodel/platform/vcs import noIndexLockGitArgs, GitCallKind, gitCallEnv,
  GitAnswer, GitCommandLine, gitCommandLineOf, gitCommandLineFor,
  gitFilterNamesLine, readsFilters, ok, env, comparesFiles, gitRefusal
import ../../../common/[git_own_directory_node, git_own_settings, tool_lookup,
  tool_lookup_node]
from ../../viewmodel/viewmodels/agent_prompt_context import contextPromptText

proc getEnv(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc normalizePath(p: cstring): cstring {.importjs: "require('path').resolve(#)".}
proc tryParseJsonStringArray(raw: cstring): JsObject {.importjs: """
(function(val) {
  try {
    var parsed = JSON.parse(val);
    if (Array.isArray(parsed)) {
      return parsed.map(function(item) { return String(item); });
    }
  } catch (e) {}
  return null;
})(#)""".}
proc safeJsonStringify(obj: JsObject): cstring {.importjs: """
(function(v) {
  if (v === undefined || v === null) return '';
  if (typeof v === 'string') return v;
  try { return JSON.stringify(v); } catch (e) { return ''; }
})(#)""".}

const
  AgentCommandEnvVar* = "CODETRACER_AGENT_ACP_COMMAND"
  AgentArgsEnvVar* = "CODETRACER_AGENT_ACP_ARGS"
  defaultCmd = cstring"codex-acp"
  defaultArgs: seq[cstring] = @[]

proc parseAcpArgs*(raw: string): seq[cstring] =
  ## Parse `CODETRACER_AGENT_ACP_ARGS` from either a JSON string array
  ## (e.g. `["--scenario", "/path/with spaces/s.yaml", "--disable-follower"]`)
  ## or shell-style whitespace/quote-delimited arguments matching
  ## `native_agent_host.nim`.
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return @[]
  if trimmed[0] == '[':
    let parsed = tryParseJsonStringArray(cstring(trimmed))
    if not parsed.isNull and not parsed.isUndefined:
      let arr = parsed.to(seq[cstring])
      for item in arr:
        if item.len > 0:
          result.add(item)
      return result
  var current = ""
  var inSingle = false
  var inDouble = false
  var escaped = false
  var hasToken = false
  for ch in trimmed:
    if escaped:
      current.add(ch)
      hasToken = true
      escaped = false
    elif ch == '\\' and not inSingle:
      escaped = true
      hasToken = true
    elif ch == '\'' and not inDouble:
      inSingle = not inSingle
      hasToken = true
    elif ch == '"' and not inSingle:
      inDouble = not inDouble
      hasToken = true
    elif ch in {' ', '\t', '\r', '\n'} and not inSingle and not inDouble:
      if hasToken:
        result.add(cstring(current))
        current = ""
        hasToken = false
    else:
      current.add(ch)
      hasToken = true
  if hasToken:
    result.add(cstring(current))

proc resolveAcpLaunchConfig*(envCmd, envArgs: string): tuple[cmd: cstring, args: seq[cstring]] =
  ## Resolve the ACP command and arguments from `CODETRACER_AGENT_ACP_COMMAND`
  ## and `CODETRACER_AGENT_ACP_ARGS`, falling back to `codex-acp` and `@[]`.
  let trimmedCmd = envCmd.strip()
  let cmd = if trimmedCmd.len > 0: cstring(trimmedCmd) else: defaultCmd
  let args =
    if envArgs.strip().len > 0:
      parseAcpArgs(envArgs)
    else:
      defaultArgs
  (cmd, args)

proc spawnProcess(cmd: cstring, args: seq[cstring]): JsObject {.
  importjs: "require('child_process').spawn(#, #, { stdio: ['pipe', 'pipe', 'inherit'], windowsHide: true })".}

proc stdoutOf(p: JsObject): JsObject {.importjs: "#.stdout".}
proc stdinOf(p: JsObject): JsObject {.importjs: "#.stdin".}

proc toWebReadable(nodeReadable: JsObject): WebReadableStream {.
  importjs: "require('node:stream').Readable.toWeb(#)".}

proc toWebWritable(nodeWritable: JsObject): WebWritableStream {.
  importjs: "require('node:stream').Writable.toWeb(#)".}

proc jsHasKey(obj: JsObject; key: cstring): bool {.importjs: "#.hasOwnProperty(#)".}
proc jsTypeof(obj: JsObject): cstring {.importjs: "typeof #".}

proc initRequest(): JsObject {.importjs: "({ protocolVersion: __acpSdk.PROTOCOL_VERSION, clientCapabilities: {} })".}
proc newSessionRequest(mcpServers: JsObject): JsObject {.importjs: "({ cwd: process.cwd(), mcpServers: # || [] })".}
proc loadSessionRequest(sessionId: cstring, mcpServers: JsObject): JsObject {.importjs: "({ cwd: process.cwd(), sessionId: #, mcpServers: # || [] })".}

proc promptRequest(sessionId: cstring, message: cstring): JsObject {.importjs: "({ sessionId: #, prompt: [{ type: 'text', text: # }] })".}

proc stringify(obj: JsObject): cstring {.importjs: "JSON.stringify(#)".}

proc readFileUtf8(path: cstring): Future[cstring] {.importjs: "require('fs').promises.readFile(#, 'utf8')".}
proc writeFileUtf8(path: cstring, content: cstring): Future[void] {.importjs: "require('fs').promises.writeFile(#, #, 'utf8')".}

# Git, for the agent pane's change detection. Every call goes through
# `gitRead`, which starts its argv with the shared `NoIndexLockGitOptions`
# (`platform/vcs`): these reads run at the start and end of every prompt, and
# a read must never write the user's index nor take its lock — a CodeTracer
# killed while git held `.git/index.lock` left the checkout unusable (VCS-Panel
# .md, "Reading the repository never takes the index lock").
proc gitStdoutSync(git: cstring; args: seq[cstring]; env: seq[seq[cstring]]): JsObject {.importjs: """
(function(git, a, e) {
  try {
    const r = require('child_process').spawnSync(git, a,
      { encoding: 'utf8', timeout: 10000, cwd: process.cwd(),
        env: Object.assign({}, process.env, Object.fromEntries(e)) });
    return (!r.error && r.status === 0) ? (r.stdout || '') : null;
  } catch (_) { return null; }
})(#, #, #)""".}
proc resolveFromCwd(p: cstring): cstring {.importjs: "require('path').resolve(process.cwd(), #)".}
proc relativeToCwd(p: cstring): cstring {.importjs: "require('path').relative(process.cwd(), #)".}

proc gitRead(args: openArray[string]): tuple[ok: bool, output: string] =
  ## git's stdout for `args`, run in this process's working directory; not
  ## ok when git could not be run, timed out (10 s) or exited non-zero.
  proc start(line: GitCommandLine): JsObject =
    var argv: seq[cstring] = @[]
    for a in noIndexLockGitArgs(line): argv.add cstring(a)
    var env: seq[seq[cstring]] = @[]
    for (name, value) in gitCallEnv(gckRead, []) & line.env:
      env.add @[cstring(name), cstring(value)]
    gitStdoutSync(programToStart(cstring"git"), argv, env)
  proc ask(question: GitCommandLine): GitAnswer =
    let raw = start(question)
    if raw.isNull or raw.isUndefined: (code: 1, output: "")
    else: (code: 0, output: $raw.to(cstring))
  var directory = ""
  defer: removeOwnDirectory(directory)
  var line = gitCommandLineOf(gckRead, args, question, ask(question))
  if comparesFiles(gckRead, args) and gitRefusal().len == 0:
    var own = ownSettings(args)
    while own.next.more:
      own.told(ask(own.next.line))
    if own.problem.len == 0:
      directory = makeOwnDirectory(own).directory
      if directory.len > 0: line = ownCommandLine(own, directory)
  if not line.ok: return (false, "")
  let raw = start(line)
  if raw.isNull or raw.isUndefined: (false, "")
  else: (true, $raw.to(cstring))

proc gitFileAtHead(absPath: cstring): cstring =
  ## The content of a file at git HEAD (empty if the file is new/untracked).
  let (ok, output) = gitRead(["show", "HEAD:" & $relativeToCwd(absPath)])
  if ok: cstring(output) else: cstring""

proc gitVisibleChanges(): seq[cstring] =
  ## Every file whose content differs from HEAD, plus every untracked file
  ## that is not ignored, as absolute paths.
  ##
  ## `--numstat`, not `--name-only`: with `diff.autoRefreshIndex` off (part of
  ## the shared options) `--name-only` also lists a file whose mtime alone
  ## changed, while `--numstat` compares its content and leaves it out, as
  ## `--name-only` used to when git refreshed the index. `-z` keeps names
  ## verbatim (no C-style quoting) and spells a rename as an empty name
  ## followed by the old and the new path; the new one is listed, as
  ## `--name-only` lists it. https://git-scm.com/docs/git-diff#_other_diff_formats
  let (diffOk, numstat) = gitRead(["diff", "--numstat", "-z", "HEAD"])
  if diffOk:
    let fields = numstat.split('\0')
    var i = 0
    while i < fields.len:
      let parts = fields[i].split('\t', maxsplit = 2)
      if parts.len == 3 and parts[2].len > 0:
        result.add resolveFromCwd(cstring(parts[2]))
        inc i
      elif parts.len == 3 and i + 2 < fields.len:
        result.add resolveFromCwd(cstring(fields[i + 2]))
        i += 3
      else:
        inc i
  let (untrackedOk, untracked) =
    gitRead(["ls-files", "-z", "--others", "--exclude-standard"])
  if untrackedOk:
    for p in untracked.split('\0'):
      if p.len > 0:
        result.add resolveFromCwd(cstring(p))



proc makeClient(onRequestPermission: js, onSessionUpdate: js, onWriteTextFile: js, onReadTextFile: js, onCreateTerminal: js): JsObject {.importjs: "(() => ({ requestPermission: async (params) => await #(params), sessionUpdate: async (params) => await #(params), writeTextFile: async (params) => await #(params), readTextFile: async (params) => await #(params), createTerminal: async (params) => await #(params), extMethod: async () => ({}), extNotification: async () => {} }))()".}
proc asFactory(obj: JsObject): js {.importjs: "(function(v){ return function(){ return v; }; })(#)".}

proc sessionIdFrom(response: JsObject): cstring {.importjs: "((resp) => (resp && resp.sessionId) || 'session-1')(#)".}
proc stopReasonFrom(response: JsObject): cstring {.importjs: "((resp) => (resp && resp.stopReason) || '')(#)".}

proc log(obj: JsObject) {.importjs: "console.log(#)"}

type
  SessionState = object
    currentMessageId: cstring
    aggregatedContent: cstring
    collectedUpdates: seq[JsObject]
    activePrompt: bool

var msgId = 100
var terminalCounter = 0
var acpProcess: JsObject
var acpStream: AcpStream
var acpClient: ClientSideConnection
var acpInitialized = false
var sessionsById: Table[cstring, SessionState] = initTable[cstring, SessionState]()
var acpSessionIdsByClient: Table[cstring, cstring] = initTable[cstring, cstring]()
var clientSessionIdsByAcp: Table[cstring, cstring] = initTable[cstring, cstring]()
# Cache originals before writes so we can render diffs when ACP only sends the
# new content (consumed per tool_call_update event).
var originalFileCache: Table[cstring, cstring] = initTable[cstring, cstring]()
# Per-session set of file paths touched by the agent (any tool), used at session
# completion to compute authoritative diffs for ALL touched files.
var sessionTouchedPaths: Table[cstring, seq[cstring]] = initTable[cstring, seq[cstring]]()
# Paths written via the writeTextFile ACP callback (session-agnostic, single session assumed).
var writeTrackedPaths: seq[cstring] = @[]
# Snapshot of file content BEFORE the agent first touched it during the current
# prompt (not consumed by tool_call_update, lives until end-of-session diff computation).
# Key: absolute file path. Only the FIRST write per file per prompt is stored.
var promptOriginalCache: Table[cstring, cstring] = initTable[cstring, cstring]()
# Last known file content after each prompt's diff computation. Used as the original
# baseline for the NEXT prompt when the agent uses bash (or any tool that modifies
# files without going through ACP writeTextFile or producing a structured filediff).
var lastKnownContent: Table[cstring, cstring] = initTable[cstring, cstring]()
# Git-level snapshot of changed+new files captured just before each prompt starts.
# Used at end of prompt to find only what the agent changed during this prompt.
var promptGitBaseline: seq[cstring] = @[]

proc getSessionState(sessionId: cstring; state: var SessionState): bool =
  if sessionsById.hasKey(sessionId):
    state = sessionsById[sessionId]
    true
  else:
    false

proc saveSessionState(sessionId: cstring; state: SessionState) =
  sessionsById[sessionId] = state

# WHOSE AGENT SESSION. `ct host` serves several clients from this one index
# process and this one agent connection (`index/host_clients`; `CLI/ct/host.md`
# "Sessions are isolated"). A page names its agent session with an id of its
# own (`agent-session-<component id>`), which every page chooses alike, so the
# page's id is scoped by the client that sent it (`currentClientKey`). The
# agent's callbacks arrive on the agent connection, not in a client's request,
# so each ACP session records the client that opened it and its callbacks run
# as that client's (`runAsSessionOwner`): what they send reaches that client
# alone. On the desktop there are no clients: the key is "", the owner nil,
# and everything behaves as before.
var acpSessionOwners: Table[cstring, JsObject] = initTable[cstring, JsObject]()

proc scopedClientSession(clientSessionId: cstring): cstring =
  ## The page's session id, scoped by the client being served.
  let client = currentClientKey()
  if client.len == 0: clientSessionId
  else: client & cstring"/" & clientSessionId

proc acpSessionForClient(clientSessionId: cstring): cstring =
  let key = scopedClientSession(clientSessionId)
  if acpSessionIdsByClient.hasKey(key):
    acpSessionIdsByClient[key]
  else:
    cstring""

proc mayUseAcpSession(acpSessionId: cstring): bool =
  ## Whether the client being served may prompt, stop or cancel
  ## `acpSessionId`: its own, or one no client owns (the desktop's).
  let owner = acpSessionOwners.getOrDefault(acpSessionId)
  owner.isNil or owner == currentClient()

proc callWith(fn: js; arg: JsObject): JsObject {.importjs: "#(#)".}

proc runAsSessionOwner(handler: js): js =
  ## `handler` (an agent callback taking `{sessionId, …}`), run as the client
  ## that opened that ACP session, when one did.
  functionAsJS(proc(params: JsObject): JsObject =
    let acpSessionId =
      if not params.isNil and not params.isUndefined and
         jsHasKey(params, cstring"sessionId"):
        params[cstring"sessionId"].to(cstring)
      else:
        cstring""
    let owner = acpSessionOwners.getOrDefault(acpSessionId)
    if owner.isNil:
      callWith(handler, params)
    else:
      callWith(wrapAsClient(owner, handler), params))

proc clientSessionForAcp(acpSessionId: cstring): cstring =
  if clientSessionIdsByAcp.hasKey(acpSessionId):
    clientSessionIdsByAcp[acpSessionId]
  else:
    cstring""

let handleCreateTerminal = functionAsJS(proc(params: JsObject): Future[JsObject] {.async.} =
  terminalCounter += 1
  let acpSessionId =
    if jsHasKey(params, cstring"sessionId"):
      params[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let clientSessionId = clientSessionForAcp(acpSessionId)
  let terminalId =
    if jsHasKey(params, cstring"id"):
      params[cstring"id"].to(cstring)
    else:
      cstring(fmt"acp-term-{terminalCounter}")
  # Notify renderer so it can open/attach a terminal UI when we eventually wire it.
  mainWindow.webContents.send("CODETRACER::acp-create-terminal", js{
    "id": terminalId,
    "sessionId": acpSessionId,
    "clientSessionId": clientSessionId,
    "params": params
  })

  return js{ "id": terminalId }
)

let handleReadTextFile = functionAsJS(proc(params: JsObject): Future[JsObject] {.async.} =
  let path =
    if jsHasKey(params, cstring"path"):
      params[cstring"path"].to(cstring)
    else:
      cstring""

  if path.len == 0:
    return js{ "error": "missing path" }

  try:
    let content = await readFileUtf8(path)
    return js{ "content": content }
  except:
    return js{ "error": cstring(fmt"[acp_ipc] readTextFile failed: {getCurrentExceptionMsg()}") }
)

let handleWriteTextFile = functionAsJS(proc(params: JsObject): Future[JsObject] {.async.} =
  let rawPath =
    if jsHasKey(params, cstring"path"):
      params[cstring"path"].to(cstring)
    else:
      cstring""
  let content =
    if jsHasKey(params, cstring"content"):
      params[cstring"content"].to(cstring)
    else:
      cstring""
  let path = if rawPath.len > 0: resolveFromCwd(rawPath) else: rawPath

  if path.len == 0:
    return js{ "error": "missing path" }
  try:
    # Capture the previous contents (best-effort) so diffs can render even when
    # ACP only provides the new text.
    var prevContent = cstring""
    if not originalFileCache.hasKey(path):
      try:
        prevContent = await readFileUtf8(path)
        originalFileCache[path] = prevContent
      except:
        discard
    else:
      prevContent = originalFileCache[path]
    # promptOriginalCache stores the FIRST pre-write content for each file per
    # prompt so the end-of-session diff shows only what the agent changed, not
    # the full file (critical for untracked files not in git HEAD).
    if not promptOriginalCache.hasKey(path):
      promptOriginalCache[path] = prevContent

    await writeFileUtf8(path, content)
    # Track every path written so end-of-session diffs can cover them all.
    var alreadyTracked = false
    for tp in writeTrackedPaths:
      if tp == path:
        alreadyTracked = true
        break
    if not alreadyTracked:
      writeTrackedPaths.add(path)
    # Notify renderer so open Monaco tabs can reload updated content.
    mainWindow.webContents.send("CODETRACER::reload-file", js{ "path": path })
    return js{ "ok": true }
  except:
    return js{ "error": cstring(fmt"[acp_ipc] writeTextFile failed: {getCurrentExceptionMsg()}") }
)

let handleRequestPermission = functionAsJS(proc(params: JsObject): Future[JsObject] {.async.} =
  # Default: allow the "allow_always" option if present, else first option.
  let options =
    if jsHasKey(params, cstring"options"):
      params[cstring"options"]
    else:
      jsUndefined

  var optionId = cstring""
  if not options.isUndefined:
    try:
      let opts = options.to(seq[JsObject])
      for opt in opts:
        if jsHasKey(opt, cstring"kind") and opt[cstring"kind"].to(cstring) == cstring"allow_always" and jsHasKey(opt, cstring"optionId"):
          optionId = opt[cstring"optionId"].to(cstring)
          break
      if optionId.len == 0 and opts.len > 0 and jsHasKey(opts[0], cstring"optionId"):
        optionId = opts[0][cstring"optionId"].to(cstring)
    except:
      discard

  return js{
    "outcome": js{
      "outcome": cstring"selected",
      "optionId": optionId
    },
    "options": options
  }
)

proc sendToolPermission(connection: ClientSideConnection; params: JsObject) {.async.} =
  # Own the send's asynchronous failure without suspending session updates:
  # handleSessionUpdate saves a local SessionState snapshot after dispatch.
  # Keeping the await in this helper avoids overwriting a later update with
  # that snapshot when the transport settles.
  try:
    await connection.extNotification(cstring"tool_permission", params)
  except:
    errorPrint cstring(fmt"[acp_ipc] auto-allow tool permission failed: {getCurrentExceptionMsg()}")

let handleSessionUpdate = functionAsJS(proc(params: JsObject) {.async.} =
  let acpSessionId =
    if jsHasKey(params, cstring"sessionId"):
      params[cstring"sessionId"].to(cstring)
    else:
      cstring""

  let clientSessionId = clientSessionForAcp(acpSessionId)
  if clientSessionId.len == 0:
    return

  var state: SessionState
  if acpSessionId.len == 0 or not getSessionState(acpSessionId, state):
    # unknown session; ignore
    return
  if not state.activePrompt:
    return

  var updateKind = cstring""
  if jsHasKey(params, cstring"update"):
    let u = params[cstring"update"]
    if jsHasKey(u, cstring"sessionUpdate"):
      updateKind = u[cstring"sessionUpdate"].to(cstring)
  let contentLen =
    if jsHasKey(params, cstring"update") and jsHasKey(params[cstring"update"], cstring"content"):
      stringify(params[cstring"update"][cstring"content"]).len
    else:
      0
  var contentPreview = cstring""
  if jsHasKey(params, cstring"update") and jsHasKey(params[cstring"update"], cstring"content"):
    let contentStr = $stringify(params[cstring"update"][cstring"content"])
    if contentStr.len > 200:
      contentPreview = contentStr[0..199].cstring
    else:
      contentPreview = contentStr.cstring

  echo fmt"[acp_ipc] update sessionId={acpSessionId} clientSessionId={clientSessionId} kind={updateKind} contentLen={contentLen} contentPreview={contentPreview}"

  state.collectedUpdates.add(params)

  try:
    if jsHasKey(params, cstring"update"):
      let updateObj = params[cstring"update"]

      if jsHasKey(updateObj, cstring"sessionUpdate"):
        let updateKind = updateObj[cstring"sessionUpdate"].to(cstring)
        if updateKind == cstring"tool_call":
          let toolCallId =
            if jsHasKey(updateObj, cstring"toolCallId"):
              updateObj[cstring"toolCallId"].to(cstring)
            else:
              cstring""
          let toolTitle =
            if jsHasKey(updateObj, cstring"title"):
              updateObj[cstring"title"].to(cstring)
            else:
              cstring""
          # Forward tool call info (including rawInput) to the renderer so it can
          # display tool pills and drive live debugger sync in real-time.
          let toolCallPayload = js{
            "sessionId": acpSessionId,
            "clientSessionId": clientSessionId,
            "messageId": state.currentMessageId,
            "id": cstring("tool-" & $toolCallId),
            "toolCallId": toolCallId,
            "toolName": toolTitle
          }
          if jsHasKey(updateObj, cstring"rawInput") and
             not updateObj[cstring"rawInput"].isNull and
             not updateObj[cstring"rawInput"].isUndefined:
            toolCallPayload[cstring"rawInput"] = updateObj[cstring"rawInput"]
            let rawJson = safeJsonStringify(updateObj[cstring"rawInput"])
            if rawJson.len > 0:
              toolCallPayload[cstring"rawInputJson"] = rawJson
          mainWindow.webContents.send("CODETRACER::acp-tool-call", toolCallPayload)
          if jsHasKey(updateObj, cstring"options"):
            # Permission-like tool call: auto-allow the allow_always option when present.
            try:
              let opts = updateObj[cstring"options"].to(seq[JsObject])
              var optionId = cstring""
              for opt in opts:
                if jsHasKey(opt, cstring"kind") and opt[cstring"kind"].to(cstring) == cstring"allow_always" and jsHasKey(opt, cstring"optionId"):
                  optionId = opt[cstring"optionId"].to(cstring)
                  break
              if optionId.len == 0 and opts.len > 0 and jsHasKey(opts[0], cstring"optionId"):
                optionId = opts[0][cstring"optionId"].to(cstring)

              if optionId.len > 0:
                discard sendToolPermission(acpClient, js{
                  "sessionId": acpSessionId,
                  "toolCallId": toolCallId,
                  "outcome": js{
                    "outcome": cstring"selected",
                    "optionId": optionId
                  }
                })
            except:
              errorPrint cstring(fmt"[acp_ipc] auto-allow tool permission failed: {getCurrentExceptionMsg()}")
        if updateKind == cstring"agent_message_chunk" and state.currentMessageId.len > 0 and
           jsHasKey(updateObj, cstring"content") and
           jsHasKey(updateObj[cstring"content"], cstring"text"):
          let chunk = updateObj[cstring"content"][cstring"text"].to(cstring)
          state.aggregatedContent &= chunk
          mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
            "sessionId": acpSessionId,
            "clientSessionId": clientSessionId,
            "id": state.currentMessageId,
            "content": chunk
          })
        if updateKind == cstring"agent_message_chunk" and state.currentMessageId.len > 0 and
           jsHasKey(updateObj, cstring"content") and
           jsHasKey(updateObj[cstring"content"], cstring"type") and
           updateObj[cstring"content"][cstring"type"].to(cstring) == cstring"image":
          let contentObj = updateObj[cstring"content"]
          var dataUri = cstring""
          if jsHasKey(contentObj, cstring"uri"):
            let uriVal = contentObj[cstring"uri"].to(cstring)
            if uriVal.len > 0:
              dataUri = uriVal
          if dataUri.len == 0 and jsHasKey(contentObj, cstring"data"):
            let b64 = contentObj[cstring"data"].to(cstring)
            if b64.len > 0:
              let mime = if jsHasKey(contentObj, cstring"mimeType"): contentObj[cstring"mimeType"].to(cstring) else: cstring"image/png"
              dataUri = cstring("data:" & $mime & ";base64," & $b64)
          if dataUri.len > 0:
            mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
              "sessionId": acpSessionId,
              "clientSessionId": clientSessionId,
              "id": state.currentMessageId,
              "image": dataUri
            })
        if updateKind == cstring"tool_call_update":
          # Forward file/content tool outputs directly to the renderer so the AgentActivity can render them.
          let toolCallId =
            if jsHasKey(updateObj, cstring"toolCallId"):
              updateObj[cstring"toolCallId"].to(cstring)
            else:
              cstring""
          var original = cstring""
          var modified = cstring""
          var path = cstring""
          if jsHasKey(updateObj, cstring"rawOutput") and jsHasKey(updateObj[cstring"rawOutput"], cstring"output"):
            original = updateObj[cstring"rawOutput"][cstring"output"].to(cstring)
          if jsHasKey(updateObj, cstring"rawOutput") and jsHasKey(updateObj[cstring"rawOutput"], cstring"filediff"):
            let fd = updateObj[cstring"rawOutput"][cstring"filediff"]
            if path.len == 0 and jsHasKey(fd, cstring"file"):
              path = fd[cstring"file"].to(cstring)
            if original.len == 0 and jsHasKey(fd, cstring"original"):
              original = fd[cstring"original"].to(cstring)
            if modified.len == 0 and jsHasKey(fd, cstring"modified"):
              modified = fd[cstring"modified"].to(cstring)
            if modified.len == 0 and jsHasKey(fd, cstring"newText"):
              modified = fd[cstring"newText"].to(cstring)
          if jsHasKey(updateObj, cstring"rawInput"):
            let rawInput = updateObj[cstring"rawInput"]
            if jsHasKey(rawInput, cstring"content"):
              modified = rawInput[cstring"content"].to(cstring)
            if jsHasKey(rawInput, cstring"filePath"):
              path = rawInput[cstring"filePath"].to(cstring)
            elif jsHasKey(rawInput, cstring"filepath"):
              path = rawInput[cstring"filepath"].to(cstring)
            elif jsHasKey(rawInput, cstring"path"):
              path = rawInput[cstring"path"].to(cstring)
          # Fallbacks: newer payloads may carry the path/new text only in "content".
          if path.len == 0 and jsHasKey(updateObj, cstring"content"):
            try:
              let contentItems = updateObj[cstring"content"].to(seq[JsObject])
              for item in contentItems:
                if jsHasKey(item, cstring"path"):
                  path = item[cstring"path"].to(cstring)
                if jsHasKey(item, cstring"text"):
                  modified = item[cstring"text"].to(cstring)
                elif jsHasKey(item, cstring"newText"):
                  modified = item[cstring"newText"].to(cstring)
                elif jsHasKey(item, cstring"modified"):
                  modified = item[cstring"modified"].to(cstring)
                if original.len == 0 and jsHasKey(item, cstring"original"):
                  original = item[cstring"original"].to(cstring)
                if path.len > 0 and modified.len > 0:
                  break
            except:
              let contentObj = updateObj[cstring"content"]
              if jsHasKey(contentObj, cstring"path"):
                path = contentObj[cstring"path"].to(cstring)
              if modified.len == 0:
                if jsHasKey(contentObj, cstring"text"):
                  modified = contentObj[cstring"text"].to(cstring)
                elif jsHasKey(contentObj, cstring"newText"):
                  modified = contentObj[cstring"newText"].to(cstring)
          # Another fallback for path: some payloads nest it under location.
          if path.len == 0 and jsHasKey(updateObj, cstring"location") and jsHasKey(updateObj[cstring"location"], cstring"path"):
            path = updateObj[cstring"location"][cstring"path"].to(cstring)

          # If ACP only delivered the new content, try to recover the original
          # from our pre-write cache, or as a last resort from disk.
          if original.len == 0 and path.len > 0 and originalFileCache.hasKey(path):
            original = originalFileCache[path]
            originalFileCache.del(path)
          if original.len == 0 and path.len > 0:
            try:
              original = await readFileUtf8(path)
            except:
              discard
          # If ACP omitted the modified text, fall back to the current file
          # contents so the renderer still shows a diff.
          if modified.len == 0 and path.len > 0:
            try:
              modified = await readFileUtf8(path)
            except:
              discard

          # Snapshot the pre-modification original for the authoritative end-of-session diff.
          # str_replace_editor and similar tools supply the real pre-modification content in
          # rawOutput.filediff.original; saving it here ensures the end-of-prompt loop uses
          # the correct baseline instead of falling back to an empty original.
          if path.len > 0 and original.len > 0 and not promptOriginalCache.hasKey(path):
            promptOriginalCache[path] = original

          # Log what we are about to forward (trim content to avoid huge console noise).
          let origPreview =
            block:
              let s = $original
              (if s.len > 200: (s[0 .. 199] & "...") else: s).cstring
          let modPreview =
            block:
              let s = $modified
              (if s.len > 200: (s[0 .. 199] & "...") else: s).cstring
          echo fmt"[acp_ipc] render-diff payload path={path} origLen={original.len} modLen={modified.len} origPreview={origPreview} modPreview={modPreview}"

          if path.len > 0 and (original.len > 0 or modified.len > 0) and original != modified:
            mainWindow.webContents.send("CODETRACER::acp-render-diff", js{
              "sessionId": acpSessionId,
              "clientSessionId": clientSessionId,
              "id": toolCallId,
              "path": path,
              "original": original,
              "modified": modified
            })
            # Track every path the agent touches for authoritative end-of-session diffs.
            if not sessionTouchedPaths.hasKey(acpSessionId):
              sessionTouchedPaths[acpSessionId] = @[]
            var touched = sessionTouchedPaths[acpSessionId]
            var alreadyTracked = false
            for tp in touched:
              if tp == path:
                alreadyTracked = true
                break
            if not alreadyTracked:
              touched.add(path)
            sessionTouchedPaths[acpSessionId] = touched
        if updateKind == cstring"tool_call_update":
          let toolCallIdForUpdate =
            if jsHasKey(updateObj, cstring"toolCallId"):
              updateObj[cstring"toolCallId"].to(cstring)
            else:
              cstring""
          let statusForUpdate =
            if jsHasKey(updateObj, cstring"status"):
              updateObj[cstring"status"].to(cstring)
            else:
              cstring"completed"
          if toolCallIdForUpdate.len > 0:
            let updatePayload = js{
              "sessionId": acpSessionId,
              "clientSessionId": clientSessionId,
              "toolCallId": toolCallIdForUpdate,
              "status": statusForUpdate
            }
            if jsHasKey(updateObj, cstring"title"):
              let updateTitle = updateObj[cstring"title"].to(cstring)
              if updateTitle.len > 0:
                updatePayload[cstring"toolName"] = updateTitle
            if jsHasKey(updateObj, cstring"rawInput") and
               not updateObj[cstring"rawInput"].isNull and
               not updateObj[cstring"rawInput"].isUndefined:
              updatePayload[cstring"rawInput"] = updateObj[cstring"rawInput"]
              let rawJson = safeJsonStringify(updateObj[cstring"rawInput"])
              if rawJson.len > 0:
                updatePayload[cstring"rawInputJson"] = rawJson
            mainWindow.webContents.send("CODETRACER::acp-tool-call-update", updatePayload)
        if updateKind == cstring"tool_call_update":
          try:
            let updateTitleStr =
              if jsHasKey(updateObj, cstring"title"):
                ($updateObj[cstring"title"].to(cstring)).toLowerAscii()
              else:
                ""
            let isDebuggerSyncTool =
              isUiMcpToolName(updateTitleStr) or
              updateTitleStr.contains("get_state") or
              updateTitleStr.contains("jump_to_value_origin") or
              updateTitleStr.contains("add_tracepoint") or
              updateTitleStr.contains("step_to_tracepoint_row") or
              updateTitleStr.contains("step_to_event") or
              updateTitleStr.contains("re_record_trace") or
              (jsHasKey(updateObj, cstring"rawInput") and
               not updateObj[cstring"rawInput"].isNull and
               not updateObj[cstring"rawInput"].isUndefined and
               not jsHasKey(updateObj[cstring"rawInput"], cstring"content") and
               (jsHasKey(updateObj[cstring"rawInput"], cstring"expression") or
                jsHasKey(updateObj[cstring"rawInput"], cstring"variable") or
                jsHasKey(updateObj[cstring"rawInput"], cstring"varName") or
                jsHasKey(updateObj[cstring"rawInput"], cstring"row")))
            var path = cstring""
            if not isDebuggerSyncTool and jsHasKey(updateObj, cstring"rawInput"):
              let rawIn = updateObj[cstring"rawInput"]
              if jsHasKey(rawIn, cstring"filepath"):
                path = rawIn[cstring"filepath"].to(cstring)
              elif jsHasKey(rawIn, cstring"filePath"):
                path = rawIn[cstring"filePath"].to(cstring)
              elif jsHasKey(rawIn, cstring"path"):
                path = rawIn[cstring"path"].to(cstring)

            if not isDebuggerSyncTool and path.len == 0 and jsHasKey(updateObj, cstring"content"):
              try:
                let contentItems = updateObj[cstring"content"].to(seq[JsObject])
                for item in contentItems:
                  if jsHasKey(item, cstring"type") and item[cstring"type"].to(cstring) == cstring"diff" and
                     jsHasKey(item, cstring"path"):
                    path = item[cstring"path"].to(cstring)
                    break
              except:
                let contentObj = updateObj[cstring"content"]
                if jsHasKey(contentObj, cstring"path"):
                  path = contentObj[cstring"path"].to(cstring)
            if path.len == 0 and jsHasKey(updateObj, cstring"location") and jsHasKey(updateObj[cstring"location"], cstring"path"):
              path = updateObj[cstring"location"][cstring"path"].to(cstring)

            if path.len == 0 and jsHasKey(updateObj, cstring"rawOutput"):
              let rawOut = updateObj[cstring"rawOutput"]
              if jsHasKey(rawOut, cstring"filediff") and jsHasKey(rawOut[cstring"filediff"], cstring"file"):
                path = rawOut[cstring"filediff"][cstring"file"].to(cstring)

            if path.len > 0:
              mainWindow.webContents.send("CODETRACER::reload-file", js{ "path": path })
              mainWindow.webContents.send("CODETRACER::change-file", js{ "path": path })
              # Track path for end-of-session diffs even when the streaming diff block
              # couldn't find original/modified content (e.g. bash tool calls where the
              # agent puts the path in rawInput but produces no structured filediff output).
              if not sessionTouchedPaths.hasKey(acpSessionId):
                sessionTouchedPaths[acpSessionId] = @[]
              var touchedPaths = sessionTouchedPaths[acpSessionId]
              var pathAlreadyTracked = false
              for tp in touchedPaths:
                if tp == path: pathAlreadyTracked = true; break
              if not pathAlreadyTracked: touchedPaths.add(path)
              sessionTouchedPaths[acpSessionId] = touchedPaths
          except:
            errorPrint cstring(fmt"[acp_ipc] tool_call_update reload/change-file notify failed: {getCurrentExceptionMsg()}")
  except:
    errorPrint cstring(fmt"[acp_ipc] failed to process session update: {getCurrentExceptionMsg()}")

  saveSessionState(acpSessionId, state)
)

proc ensureAcpConnection(): Future[void] {.async.} =
  if acpInitialized and not acpClient.isNil:
    return

  try:
    let (launchCmd, launchArgs) = resolveAcpLaunchConfig(
      $getEnv(cstring(AgentCommandEnvVar)),
      $getEnv(cstring(AgentArgsEnvVar)))
    echo fmt"[acp_ipc] spawning ACP agent cmd={launchCmd} argsLen={launchArgs.len}"
    let problem = relativePathProblem(AgentCommandEnvVar, $launchCmd)
    if problem.len > 0:
      errorPrint "[acp_ipc]: ", problem
      return
    acpProcess = spawnProcess(programToStart(launchCmd), launchArgs)

    acpStream = ndJsonStream(
      toWebWritable(stdinOf(acpProcess)),
      toWebReadable(stdoutOf(acpProcess)))

    # acpClient = newClientSideConnection(asFactory(makeClient(handleSessionUpdate, handleReadTextFile, handleWriteTextFile, handleCreateTerminal)), acpStream)

    acpClient = newClientSideConnection(asFactory(makeClient(
      runAsSessionOwner(handleRequestPermission),
      runAsSessionOwner(handleSessionUpdate),
      runAsSessionOwner(handleWriteTextFile),
      runAsSessionOwner(handleReadTextFile),
      runAsSessionOwner(handleCreateTerminal)
    )), acpStream)
    let initResp = await acpClient.initialize(initRequest())

    acpInitialized = true
  except:
    # assuming acp server cmd not in PATH, or other error
    errorPrint "[acp_ipc]: error: ", getCurrentExceptionMsg()
    return

proc onAcpPrompt*(sender: js, response: JsObject) {.async.} =
  if not acpInitialized or acpClient.isNil:
    discard
    return

  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    else:
      cstring""
  let requestedSessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let sessionId =
    if clientSessionId.len > 0:
      let mapped = acpSessionForClient(clientSessionId)
      if mapped.len == 0:
        errorPrint cstring(fmt"[acp_ipc] prompt for unknown clientSessionId={clientSessionId}")
        return
      mapped
    else:
      requestedSessionId

  if clientSessionId.len == 0:
    errorPrint cstring(fmt"[acp_ipc] prompt missing clientSessionId for sessionId={sessionId}")
    return

  if sessionId.len == 0:
    errorPrint cstring"[acp_ipc] prompt missing sessionId/clientSessionId"
    return

  if not mayUseAcpSession(sessionId):
    errorPrint cstring(fmt"[acp_ipc] prompt refused: sessionId={sessionId} is another client's")
    return

  var state: SessionState
  if not getSessionState(sessionId, state):
    errorPrint cstring(fmt"[acp_ipc] prompt for unknown sessionId={sessionId}")
    return

  let rawText = response[cstring"text"]
  let userText =
    block:
      let tType = jsTypeof(rawText)
      if tType == cstring"string":
        rawText.to(cstring)
      elif tType == cstring"object" and jsHasKey(rawText, cstring"text"):
        rawText[cstring"text"].to(cstring)
      else:
        stringify(rawText)

  # Prepend any file/folder context paths as a readable header so Claude has
  # the path information in-band without requiring read-file tool calls. The
  # header is the one the native front-ends send too
  # (`viewmodels/agent_prompt_context.contextPromptText`).
  let text: cstring =
    if jsHasKey(response, cstring"contextPaths"):
      let rawPaths = cast[seq[cstring]](response[cstring"contextPaths"])
      var paths: seq[string] = @[]
      for p in rawPaths:
        paths.add $p
      cstring(contextPromptText($userText, paths))
    else:
      userText

  echo fmt"[acp_ipc] prompt received clientSessionId={clientSessionId} sessionId={sessionId} text={text}"

  let messageId = cstring($msgId)
  msgId += 1

  state.currentMessageId = messageId
  state.aggregatedContent = cstring""
  state.collectedUpdates = @[]
  state.activePrompt = true
  saveSessionState(sessionId, state)

  mainWindow.webContents.send("CODETRACER::acp-prompt-start", js{
    "sessionId": sessionId,
    "clientSessionId": clientSessionId,
    "id": messageId
  })

  # Snapshot all git-visible files (modified tracked + untracked) before the prompt starts.
  # For files not yet in lastKnownContent: read and store their current content so the
  # end-of-prompt comparison can detect bash modifications to ANY of them, not just
  # previously-tracked files.  The baseline set is also used by git detection to
  # identify truly brand-new files (created from scratch during the prompt).
  promptGitBaseline = gitVisibleChanges()
  # Read content of git-visible files not yet in lastKnownContent so we have a
  # pre-prompt baseline for every file the agent might touch via bash.
  for gitPath in promptGitBaseline:
    if not lastKnownContent.hasKey(gitPath):
      try:
        let content = await readFileUtf8(gitPath)
        lastKnownContent[gitPath] = content
      except:
        discard

  # The agent may answer `session/prompt` with a JSON-RPC error instead of a
  # result: #862, where Codex refused the turn because the configured model is
  # not available to the account.  An unhandled rejection here used to end
  # this proc before the renderer heard anything, so the pane kept "Thinking"
  # for ever and the session stayed `activePrompt`.  Settling the request turns
  # the refusal into a value, and the turn then ends through the same path as
  # a successful one (the touched-file diffs below still apply: the agent may
  # have edited files before it failed), with the agent's reason attached.
  let promptOutcome = await settle(acpClient.prompt(promptRequest(sessionId, text)))
  let promptFailed = not promptOutcome[cstring"ok"].to(bool)
  let stopReason =
    if promptFailed: cstring"" else: stopReasonFrom(promptOutcome[cstring"value"])
  var failureMessage = cstring""
  if promptFailed:
    failureMessage = describeAcpError(promptOutcome[cstring"error"])
    if failureMessage.len == 0:
      failureMessage = cstring"The agent rejected the prompt without giving a reason."
    errorPrint cstring(fmt"[acp_ipc] prompt failed clientSessionId={clientSessionId} sessionId={sessionId}: {failureMessage}")

  # Compute authoritative diffs for every file the agent touched during this
  # session.  Merge paths from tool_call_update events and writeTextFile calls,
  # then for each path compute original (pre-session git content) and modified
  # (current file content) so the renderer gets accurate diffs even when the
  # agent used bash/apply_patch/str_replace_editor instead of writeTextFile.
  var allTouchedPaths: seq[cstring] = @[]
  if sessionTouchedPaths.hasKey(sessionId):
    allTouchedPaths = sessionTouchedPaths[sessionId]
  for p in writeTrackedPaths:
    var found = false
    for tp in allTouchedPaths:
      if tp == p:
        found = true
        break
    if not found:
      allTouchedPaths.add(p)
  writeTrackedPaths = @[]
  sessionTouchedPaths.del(sessionId)

  # Always check previously-known files for bash-induced changes that primary
  # tracking missed.  Run unconditionally so we catch files whether or not
  # primary tracking already found some others in this prompt.
  for prevPath, prevContent in lastKnownContent.pairs:
    try:
      let currentContent = await readFileUtf8(prevPath)
      if currentContent != prevContent:
        var alreadyTracked = false
        for tp in allTouchedPaths:
          if tp == prevPath: alreadyTracked = true; break
        if not alreadyTracked:
          allTouchedPaths.add(prevPath)
          if not promptOriginalCache.hasKey(prevPath):
            promptOriginalCache[prevPath] = prevContent
    except:
      discard

  # Git-based detection: files modified or created during this prompt that
  # weren't caught by primary tracking or lastKnownContent (e.g. brand-new
  # files written for the first time via bash this prompt).
  let gitCurrentPaths = gitVisibleChanges()
  for gitPath in gitCurrentPaths:
    # Skip files that were already changed before this prompt started.
    var wasInBaseline = false
    for bp in promptGitBaseline:
      if bp == gitPath: wasInBaseline = true; break
    if wasInBaseline: continue
    # Skip files already in the tracked set.
    var alreadyTracked = false
    for tp in allTouchedPaths:
      if tp == gitPath: alreadyTracked = true; break
    if alreadyTracked: continue
    allTouchedPaths.add(gitPath)
    # Supply the pre-prompt original from git HEAD (empty for brand-new files).
    if not promptOriginalCache.hasKey(gitPath):
      let headContent = gitFileAtHead(gitPath)
      if headContent.len > 0:
        promptOriginalCache[gitPath] = headContent

  if allTouchedPaths.len > 0:
    # Tell the renderer to reset stale incremental diffs for this message before
    # we send the fresh authoritative set.
    mainWindow.webContents.send("CODETRACER::acp-clear-diffs", js{
      "sessionId": sessionId,
      "clientSessionId": clientSessionId,
      "id": messageId
    })
    # BY INDEX, WITH AN EXPLICIT COPY, and the loop variable is the reason.
    #
    # The body `await`s, so Nim rewrites it into a closure — and a `for x in
    # seq` loop variable is `lent T` on Nim 2.2.8, which cannot be captured:
    #
    #   Error: 'filePath' is of type <lent cstring> which cannot be captured as
    #   it would violate memory safety
    #
    # This is the only loop in this file whose body awaits, which is why it is
    # the only one that needs this. The dev shell's nim-fork 2.3.1 accepts the
    # borrowed form, so the failure appears ONLY in the packaged build
    # (`nix build .#codetracer`, nim 2.2.8) — it is not something a local
    # `nim js` would have shown.
    #
    # `-d:nimNoLentIterators` is what the compiler's own hint suggests and is
    # the wrong instrument: it changes how every iterator in the program
    # behaves, to fix one capture.
    for touchedIndex in 0 ..< allTouchedPaths.len:
      let filePath: cstring = allTouchedPaths[touchedIndex]
      try:
        # Use the content snapshotted before the first write this prompt as the
        # original, so the diff shows only what the agent changed — not the full
        # file vs git HEAD (which breaks for untracked files).
        var original = cstring""
        if promptOriginalCache.hasKey(filePath):
          original = promptOriginalCache[filePath]
        var modified = cstring""
        var fileExists = false
        try:
          modified = await readFileUtf8(filePath)
          fileExists = true
        except:
          discard
        # Send diff when file exists now (even empty new file) or had content before (deletion).
        if fileExists or original.len > 0:
          mainWindow.webContents.send("CODETRACER::acp-render-diff", js{
            "sessionId": sessionId,
            "clientSessionId": clientSessionId,
            "id": messageId,
            "path": filePath,
            "original": original,
            "modified": modified
          })
        # Always track file content (even empty) so subsequent prompts can detect further changes.
        if fileExists:
          lastKnownContent[filePath] = modified
      except:
        errorPrint cstring(fmt"[acp_ipc] end-of-session diff failed for {filePath}: {getCurrentExceptionMsg()}")
  promptOriginalCache = initTable[cstring, cstring]()

  # The final message of the turn.  A failed turn carries `error` (the agent's
  # reason, for the pane to show) in place of `stopReason`: it did not stop
  # for any of ACP's stop reasons, and the renderer treats either key as the
  # end of the turn (`agent_activity.onAcpReceiveResponse`).
  let finalResponse = js{
    "sessionId": sessionId,
    "clientSessionId": clientSessionId,
    "id": messageId,
    "updates": state.collectedUpdates
  }
  if promptFailed:
    finalResponse[cstring"error"] = failureMessage
  else:
    finalResponse[cstring"stopReason"] = stopReason
  mainWindow.webContents.send("CODETRACER::acp-receive-response", finalResponse)

  # Reached on success and on failure alike, so a refused turn no longer
  # leaves the session `activePrompt` with a stale `currentMessageId`.
  state.currentMessageId = cstring""
  state.aggregatedContent = cstring""
  state.collectedUpdates = @[]
  state.activePrompt = false
  saveSessionState(sessionId, state)

proc onAcpSessionInit*(sender: js, response: JsObject) {.async.} =
  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    elif jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  if clientSessionId.len == 0:
    errorPrint cstring"[acp_ipc] session-init missing clientSessionId"
    return

  await ensureAcpConnection()

  try:
    let mcpServers = await buildActiveUiMcpServersJs(clientSessionId)
    let sessionResp = await acpClient.newSession(newSessionRequest(mcpServers))
    let acpSessionId = sessionIdFrom(sessionResp)
    let state = SessionState(
      currentMessageId: cstring"",
      aggregatedContent: cstring"",
      collectedUpdates: @[],
      activePrompt: false
    )
    saveSessionState(acpSessionId, state)
    acpSessionIdsByClient[scopedClientSession(clientSessionId)] = acpSessionId
    clientSessionIdsByAcp[acpSessionId] = clientSessionId
    let owner = currentClient()
    if not owner.isNil:
      acpSessionOwners[acpSessionId] = owner

    var workspace = cstring""
    if jsHasKey(sessionResp, cstring"_ah") and jsHasKey(sessionResp[cstring"_ah"], cstring"workspaceDir"):
      workspace = sessionResp[cstring"_ah"][cstring"workspaceDir"].to(cstring)
    echo fmt"[acp_ipc] session-init clientSessionId={clientSessionId} acpSessionId={acpSessionId} workspace={workspace}"

    mainWindow.webContents.send("CODETRACER::acp-session-ready", js{
      "sessionId": acpSessionId,
      "clientSessionId": clientSessionId,
      "response": sessionResp
    })
  except:
    let errMsg = cstring(fmt"[acp_ipc] session-init failed for clientSession={clientSessionId}: {getCurrentExceptionMsg()}")
    errorPrint errMsg
    mainWindow.webContents.send("CODETRACER::acp-session-load-error", js{
      "sessionId": clientSessionId,
      "error": errMsg
    })

proc onAcpStop*(sender: js, response: JsObject) {.async.} =
  if not acpInitialized or acpClient.isNil:
    discard
    return

  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    else:
      cstring""
  let requestedSessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let sessionId =
    if clientSessionId.len > 0:
      acpSessionForClient(clientSessionId)
    else:
      requestedSessionId

  if sessionId.len == 0 or not sessionsById.hasKey(sessionId) or
     not mayUseAcpSession(sessionId):
    discard
    return

  var state = sessionsById[sessionId]

  try:
    await acpClient.cancel(js{ "sessionId": sessionId })
    if state.currentMessageId.len > 0:
      mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
        "sessionId": sessionId,
        "id": state.currentMessageId,
        "stopReason": "cancelled"
      })
    state.currentMessageId = cstring""
    state.aggregatedContent = cstring""
    state.collectedUpdates = @[]
    state.activePrompt = false
    saveSessionState(sessionId, state)
  except:
    errorPrint cstring(fmt"[acp_ipc] stop failed: {getCurrentExceptionMsg()}")

proc onAcpCancelPrompt*(sender: js, response: JsObject) {.async.} =
  if not acpInitialized or acpClient.isNil:
    discard
    return

  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    else:
      cstring""
  let requestedSessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  let sessionId =
    if clientSessionId.len > 0:
      acpSessionForClient(clientSessionId)
    else:
      requestedSessionId

  if sessionId.len == 0 or not sessionsById.hasKey(sessionId) or
     not mayUseAcpSession(sessionId):
    discard
    return

  var state = sessionsById[sessionId]

  let requestMessageId =
    if jsHasKey(response, cstring"messageId"):
      let mid = response[cstring"messageId"].to(cstring)
      if mid.len > 0: mid else: state.currentMessageId
    else:
      state.currentMessageId

  try:
    await acpClient.cancel(js{ "sessionId": sessionId })
    if requestMessageId.len > 0:
      mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
        "sessionId": sessionId,
        "id": requestMessageId,
        "stopReason": "cancelled"
      })
    if requestMessageId == state.currentMessageId:
      state.currentMessageId = cstring""
      state.aggregatedContent = cstring""
      state.collectedUpdates = @[]
      state.activePrompt = false
      saveSessionState(sessionId, state)
  except:
    errorPrint cstring(fmt"[acp_ipc] cancel prompt failed: {getCurrentExceptionMsg()}")
