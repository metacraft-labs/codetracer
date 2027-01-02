## CI command implementations for `ct ci`.
##
## Exposes complete CLI parity with the CodeTracer CI web UI (all read and
## action commands support `--json` and authenticate strictly via `mcl login`
## credentials; pipeline producer steps `start`/`attach`/`exec`/`finish`/`run`/`log`
## also accept CI runner tokens via `CODETRACER_TOKEN` / `--token`).

import ../../common/[command_start, tool_lookup]
import std/[json, options, os, osproc, posix, streams,
            strformat, strtabs, strutils, sysrand, tables, times]
import ../cli/ct_cli_texts
import ../online_sharing/[api_client, remote_config]
import ../utilities/zip
from ../../common/git_args import args, ok, GitCallKind
from ../../common/git_process_env import gitProcessEnv, nativeGitLine
from ../utilities/bounded_http import newPrivateTempDir
import ci_state, ci_api_client, ci_safe_file, mcl_credentials, bpf_monitor
when defined(linux):
  import bpf_monitor_native
from ../trace/recorder_output import exitCodeToQuitWith

const
  LogFlushIntervalMs = 500
  LogFlushMaxLines = 100
  CancelPollIntervalMs = 10_000
  SilencePauseMs = 300_000
    ## How long a CI service that left a request unanswered is not asked again
    ## while the command runs.
  TermGracePeriodMs = 5_000

  ExitAuthRequired* = 3
  ExitForbidden* = 4

# ---------------------------------------------------------------------------
# Auth & formatting helpers
# ---------------------------------------------------------------------------

proc resolveToken*(cliToken: Option[string],
                   allowRunnerToken: bool = true): string =
  ## Resolves the bearer token strictly from `mcl login` credentials (plus
  ## CI runner tokens `--token` / `CODETRACER_TOKEN` when `allowRunnerToken`
  ## is true). Raises `ValueError` with `mcl auth login` remedy if missing.
  let auth = resolveMclAuth(cliToken = cliToken, allowRunnerToken = allowRunnerToken)
  if auth.authenticated:
    return auth.token
  raise newException(ValueError, auth.error & " " & auth.remedy)

proc resolveBaseUrl*(cliBaseUrl: Option[string]): string =
  ## Resolves the CodeTracer CI API base URL from CLI flag, env, or mcl profile.
  let auth = resolveMclAuth(cliBaseUrl = cliBaseUrl, allowRunnerToken = false)
  if auth.baseUrl.len > 0:
    return auth.baseUrl
  let rc = initRemoteConfig()
  rc.resolveBaseRemoteUrl(cliBaseUrl.get(""))

proc emitUnauthenticated*(auth: MclAuthResolution, asJson: bool) =
  if asJson:
    echo pretty(%*{
      "authenticated": false,
      "error": "unauthenticated",
      "message": auth.error,
      "profile": auth.profile,
      "source": $auth.source,
      "expired": auth.expired,
      "remedy": auth.remedy,
    })
  else:
    stderr.writeLine("Error: " & auth.error)
    stderr.writeLine("Hint: " & auth.remedy)

proc emitApiError*(err: ref CIApiError, asJson: bool): int =
  let exitCode =
    if err.statusCode == 401: ExitAuthRequired
    elif err.statusCode == 403: ExitForbidden
    else: 1
  if asJson:
    echo pretty(%*{
      "error": if err.errorCode.len > 0: err.errorCode
               elif err.statusCode == 401: "unauthenticated"
               elif err.statusCode == 403: "forbidden"
               else: "api_error",
      "statusCode": err.statusCode,
      "message": err.msg,
      "remedy": if err.statusCode == 401: MclLoginRemedy else: "",
    })
  else:
    stderr.writeLine("Error: " & err.msg)
    if err.statusCode == 401:
      stderr.writeLine("Hint: " & MclLoginRemedy)
  exitCode

proc runToJson*(r: CIRunStatus): JsonNode =
  result = %*{
    "runId": r.id,
    "tenantId": r.tenantId,
    "projectId": r.projectId,
    "sequenceNumber": r.sequenceNumber,
    "status": r.status,
    "repositoryUrl": r.repositoryUrl,
    "headCommitSha": r.commitSha,
    "baseCommitSha": r.baseCommitSha,
    "branchName": r.branchName,
    "label": r.label,
    "processMonitoring": r.processMonitoring,
    "osInfo": r.osInfo,
    "cpuModel": r.cpuModel,
    "queuedAt": r.queuedAt,
    "startedAt": r.startedAt,
    "finishedAt": r.finishedAt,
  }
  if r.durationSeconds.isSome:
    result["durationSeconds"] = %r.durationSeconds.get()
  else:
    result["durationSeconds"] = newJNull()
  if r.exitCode.isSome:
    result["exitCode"] = %r.exitCode.get()
  else:
    result["exitCode"] = newJNull()

proc projectToJson*(p: CIProjectInfo): JsonNode =
  result = %*{
    "id": p.id,
    "slug": p.slug,
    "displayName": p.displayName,
    "repositoryUrl": p.repositoryUrl,
    "defaultBranch": p.defaultBranch,
    "isRegistered": p.isRegistered,
    "runCount": p.runCount,
  }
  if p.lastRun.isSome:
    let lr = p.lastRun.get()
    result["lastRun"] = %*{
      "sequenceNumber": lr.sequenceNumber,
      "runId": lr.runId,
      "status": lr.status,
      "branchName": lr.branchName,
      "headCommitSha": lr.headCommitSha,
      "queuedAt": lr.queuedAt,
    }
  else:
    result["lastRun"] = newJNull()

proc traceToJson*(t: CIRunTraceInfo): JsonNode =
  result = %*{
    "id": t.id,
    "runId": t.runId,
    "tenantId": t.tenantId,
    "fileName": t.fileName,
    "sizeBytes": t.sizeBytes,
    "s3Key": t.s3Key,
    "contentHash": t.contentHash,
    "uploadedAt": t.uploadedAt,
  }
  if t.pid.isSome:
    result["pid"] = %t.pid.get()
  else:
    result["pid"] = newJNull()

proc shortSha(sha: string): string =
  if sha.len > 7: sha[0..6] else: sha

proc formatDurationShort(secs: Option[int]): string =
  if secs.isNone:
    return "-"
  let s = secs.get()
  if s < 60:
    return $s & "s"
  let mins = s div 60
  let rem = s mod 60
  return $mins & "m" & $rem & "s"

proc formatBytesShort(b: int64): string =
  if b < 1024: return $b & " B"
  if b < 1024 * 1024: return fmt"{b.float / 1024.0:.1f} KB"
  return fmt"{b.float / (1024.0 * 1024.0):.1f} MB"

proc detectGitInfo(dir: string): tuple[repo, commit, branch: string] =
  let gitExe = findTool("git")
  if gitExe.len == 0:
    return ("", "", "")

  proc runGit(args: seq[string]): string =
    try:
      let line = nativeGitLine(dir, args)
      if not line.ok: return ""
      let cmd = startProcess(gitExe, args = line.args, workingDir = dir,
                             env = gitProcessEnv(gckRead, args),
                             options = {poStdErrToStdOut})
      let output = cmd.outputStream.readAll().strip()
      let exitCode = waitForExit(cmd)
      if exitCode == 0:
        return output
    except CatchableError:
      discard
    return ""

  result.repo = runGit(@["remote", "get-url", "origin"])
  result.commit = runGit(@["rev-parse", "HEAD"])
  result.branch = runGit(@["rev-parse", "--abbrev-ref", "HEAD"])

proc isoTimestamp(): string =
  now().utc().format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

proc inferStatus(exitCode: int): string =
  if exitCode == 0: "Succeeded" else: "Failed"

proc resolveActiveOrArgRunId(runIdArg: Option[string]): string =
  if runIdArg.isSome and runIdArg.get().strip().len > 0:
    return runIdArg.get().strip()
  if hasActiveRun():
    return loadState().runId
  raise newException(ValueError,
    "No run ID specified and no active local CI run found. Pass <run-id> explicitly.")

# ---------------------------------------------------------------------------
# Command: whoami / auth status
# ---------------------------------------------------------------------------

proc ciWhoamiCommand*(auth: MclAuthResolution, asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let me = getMe(client, auth.token)
    if asJson:
      var tenantsArr = newJArray()
      for t in me.tenants:
        tenantsArr.add(%*{
          "tenantId": t.tenantId,
          "slug": t.slug,
          "displayName": t.displayName,
          "role": t.role,
        })
      echo pretty(%*{
        "authenticated": true,
        "source": $auth.source,
        "profile": auth.profile,
        "baseUrl": auth.baseUrl,
        "userId": me.userId,
        "email": me.email,
        "displayName": me.displayName,
        "authScheme": me.authScheme,
        "tenants": tenantsArr,
      })
    else:
      echo fmt"Authenticated as {me.email} ({me.userId})"
      echo fmt"Profile: {auth.profile} (source: {$auth.source}, scheme: {me.authScheme})"
      echo fmt"API: {auth.baseUrl}"
      if me.tenants.len > 0:
        echo "Organizations:"
        for t in me.tenants:
          echo fmt"  - {t.slug} ({t.displayName}) [{t.role}] {t.tenantId}"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: orgs
# ---------------------------------------------------------------------------

proc ciOrgsCommand*(auth: MclAuthResolution, asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let tenants = listTenants(client, auth.token)
    if asJson:
      var arr = newJArray()
      for t in tenants:
        arr.add(%*{
          "tenantId": t.tenantId,
          "slug": t.slug,
          "displayName": t.displayName,
          "role": t.role,
        })
      echo pretty(%*{"tenants": arr})
    else:
      if tenants.len == 0:
        echo "No organizations found."
      else:
        for t in tenants:
          echo fmt"{t.slug:<24} {t.displayName:<28} {t.role:<10} {t.tenantId}"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: projects (list | show | create | update | insights)
# ---------------------------------------------------------------------------

proc ciProjectsCommand*(auth: MclAuthResolution,
                        action: string,
                        slugOrId: Option[string],
                        repoUrl, displayName, defaultBranch: Option[string],
                        createToken: bool,
                        asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let tenantId = resolveTenantId(client, auth.token, auth.org)
    let act = if action.strip().len == 0: "list" else: action.strip().toLowerAscii()
    case act
    of "list":
      let projects = listProjects(client, auth.token, tenantId)
      if asJson:
        var arr = newJArray()
        for p in projects:
          arr.add(projectToJson(p))
        echo pretty(%*{"tenantId": tenantId, "items": arr})
      else:
        if projects.len == 0:
          echo "No projects found."
        else:
          for p in projects:
            let lastStatus = if p.lastRun.isSome: p.lastRun.get().status else: "NoRuns"
            let regMark = if p.isRegistered: "registered" else: "legacy"
            echo fmt"{p.slug:<28} {lastStatus:<12} runs={p.runCount:<4} [{regMark}] {p.repositoryUrl}"
      return 0
    of "show", "get":
      let target = slugOrId.get("").strip()
      if target.len == 0:
        stderr.writeLine("Error: project slug or ID is required for 'ct ci projects show <slug>'.")
        return 1
      let detail = getProject(client, auth.token, tenantId, target)
      if asJson:
        echo pretty(detail)
      else:
        let pDisp = detail{"displayName"}.getStr()
        let pSlug = detail{"slug"}.getStr()
        let pRepo = detail{"repositoryUrl"}.getStr()
        let pReg = detail{"isRegistered"}.getBool()
        let pCount = detail{"runCount"}.getInt()
        echo fmt"Project: {pDisp} ({pSlug})"
        echo fmt"Repository: {pRepo}"
        echo fmt"Registered: {pReg}  Runs: {pCount}"
        let defBranch = detail{"defaultBranch"}.getStr("")
        if defBranch.len > 0:
          echo fmt"Default branch: {defBranch}"
      return 0
    of "create":
      let repo = repoUrl.get("").strip()
      if repo.len == 0:
        stderr.writeLine("Error: --repo <repositoryUrl> is required for 'ct ci projects create'.")
        return 1
      let created = createProject(
        client, auth.token, tenantId, repo,
        displayName = displayName.get(""),
        defaultBranch = defaultBranch.get(""),
        createToken = createToken,
      )
      if asJson:
        echo pretty(created)
      else:
        let p = created{"project"}
        let pSlug = p{"slug"}.getStr()
        let pRepo = p{"repositoryUrl"}.getStr()
        echo fmt"Created project: {pSlug} ({pRepo})"
        if created.hasKey("initialToken") and created["initialToken"].kind == JObject:
          let rawTok = created["initialToken"]{"rawToken"}.getStr()
          echo fmt"Initial CI token (shown once): {rawTok}"
      return 0
    of "update":
      let target = slugOrId.get("").strip()
      if target.len == 0:
        stderr.writeLine("Error: project slug or ID is required for 'ct ci projects update <slug>'.")
        return 1
      let updated = updateProject(
        client, auth.token, tenantId, target,
        displayName = displayName.get(""),
        defaultBranch = defaultBranch.get(""),
      )
      if asJson:
        echo pretty(updated)
      else:
        let uSlug = updated{"slug"}.getStr()
        let uDisp = updated{"displayName"}.getStr()
        echo fmt"Updated project: {uSlug} ({uDisp})"
      return 0
    of "insights":
      let target = slugOrId.get("").strip()
      if target.len == 0:
        stderr.writeLine("Error: project slug or ID is required for 'ct ci projects insights <slug>'.")
        return 1
      let insights = getProjectInsights(client, auth.token, tenantId, target)
      if asJson:
        echo pretty(insights)
      else:
        let s = insights{"summary"}
        let iDisp = insights{"displayName"}.getStr()
        let iSlug = insights{"slug"}.getStr()
        let iTot = s{"totalRuns"}.getInt()
        let iPass = s{"passedRuns"}.getInt()
        let iFail = s{"failedRuns"}.getInt()
        echo fmt"Project Insights: {iDisp} ({iSlug})"
        echo fmt"Total runs: {iTot}  Passed: {iPass}  Failed: {iFail}"
        if s.hasKey("successRatePercent") and s["successRatePercent"].kind in {JFloat, JInt}:
          let rate = s["successRatePercent"].getFloat()
          echo fmt"Success rate: {rate:.1f}%"
      return 0
    else:
      stderr.writeLine(fmt"Error: unknown projects action '{act}'. Expected: list, show, create, update, insights.")
      return 1
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: runs / list
# ---------------------------------------------------------------------------

proc ciListRunsCommand*(auth: MclAuthResolution,
                        status, branch, repo, project, search: Option[string],
                        page, pageSize: int,
                        asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let tenantId = resolveTenantId(client, auth.token, auth.org)
    let projVal = project.get("").strip()
    let projId = if isUuidLike(projVal): projVal else: ""
    let projSlug = if projVal.len > 0 and not isUuidLike(projVal): projVal else: ""
    let resp = listRuns(
      client, auth.token, tenantId,
      status = status.get(""),
      branch = branch.get(""),
      repository = repo.get(""),
      projectId = projId,
      projectSlug = projSlug,
      search = search.get(""),
      page = max(1, page),
      pageSize = clamp(pageSize, 1, 200),
    )
    if asJson:
      var itemsArr = newJArray()
      for r in resp.items:
        itemsArr.add(runToJson(r))
      echo pretty(%*{
        "tenantId": tenantId,
        "totalCount": resp.totalCount,
        "page": resp.page,
        "pageSize": resp.pageSize,
        "items": itemsArr,
      })
    else:
      if resp.items.len == 0:
        echo "No CI runs found."
      else:
        for r in resp.items:
          let dur = formatDurationShort(r.durationSeconds)
          let lbl = if r.label.len > 0: " · " & r.label else: ""
          echo fmt"#{r.sequenceNumber:<4} {r.status:<10} {r.branchName:<16} {shortSha(r.commitSha):<8} {dur:<8} {r.id}{lbl}"
        echo fmt"Showing {resp.items.len} of {resp.totalCount} runs (page {resp.page})."
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: status
# ---------------------------------------------------------------------------

proc ciStatusCommand*(auth: MclAuthResolution,
                      runIdArg: Option[string],
                      asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var runId = ""
  try:
    runId = resolveActiveOrArgRunId(runIdArg)
  except ValueError as e:
    if asJson:
      echo pretty(%*{"active": false, "error": "no_run_id", "message": e.msg})
    else:
      echo "No active CI run. Pass a run ID: ct ci status <run-id>"
    return 1

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let st = getRunStatus(client, auth.token, runId)
    if asJson:
      echo pretty(runToJson(st))
    else:
      echo fmt"Run #{st.sequenceNumber} ({st.id})"
      echo fmt"Status: {st.status}"
      if st.label.len > 0: echo fmt"Label: {st.label}"
      if st.repositoryUrl.len > 0: echo fmt"Repository: {st.repositoryUrl}"
      if st.branchName.len > 0: echo fmt"Branch: {st.branchName}"
      if st.commitSha.len > 0: echo fmt"Commit: {st.commitSha}"
      echo fmt"Duration: {formatDurationShort(st.durationSeconds)}"
      if st.exitCode.isSome: echo fmt"Exit code: {st.exitCode.get()}"
      if st.processMonitoring: echo "Process monitoring: enabled"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: logs
# ---------------------------------------------------------------------------

proc ciLogsCommand*(auth: MclAuthResolution,
                    runIdArg: Option[string],
                    pid: Option[int],
                    streamFilter: Option[string],
                    afterSequence: int,
                    limit: int,
                    follow: bool,
                    rawMode: bool,
                    stripAnsi: bool,
                    asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var runId = ""
  try:
    runId = resolveActiveOrArgRunId(runIdArg)
  except ValueError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    if rawMode:
      let text = getRawLogs(
        client, auth.token, runId,
        pid = pid,
        stream = streamFilter.get(""),
        stripAnsi = stripAnsi,
      )
      stdout.write(text)
      if text.len > 0 and not text.endsWith("\n"):
        stdout.write("\n")
      return 0

    if follow:
      streamLogsSse(
        client, auth.token, runId,
        afterSequence = max(0, afterSequence),
        pid = pid,
        stream = streamFilter.get(""),
        onEvent = proc(evType, data: string) =
          if asJson:
            let parsed =
              try: parseJson(data)
              except CatchableError: %data
            echo $(%*{"event": evType, "data": parsed})
          elif evType == "log":
            try:
              let j = parseJson(data)
              if j.hasKey("lines") and j["lines"].kind == JArray:
                for ln in j["lines"]:
                  let pfx = if ln.hasKey("pid") and ln["pid"].kind == JInt: "[" & $ln["pid"].getInt() & "] " else: ""
                  echo pfx & ln{"text"}.getStr("")
            except CatchableError:
              echo data
          elif evType == "complete":
            echo "--- run complete: " & data & " ---"
      )
      return 0

    let logs = getLogs(
      client, auth.token, runId,
      afterSequence = max(0, afterSequence),
      limit = clamp(limit, 1, 1000),
      pid = pid,
      stream = streamFilter.get(""),
    )
    if asJson:
      var chunksArr = newJArray()
      for ch in logs.chunks:
        var linesArr = newJArray()
        for ln in ch.lines:
          var obj = %*{
            "ts": ln.timestamp,
            "stream": ln.stream,
            "text": ln.text,
          }
          if ln.pid.isSome:
            obj["pid"] = %ln.pid.get()
          else:
            obj["pid"] = newJNull()
          linesArr.add(obj)
        chunksArr.add(%*{"sequence": ch.sequence, "lines": linesArr})
      echo pretty(%*{
        "runId": runId,
        "chunks": chunksArr,
        "nextSequence": logs.nextSequence,
        "isFinal": logs.isFinal,
      })
    else:
      for ch in logs.chunks:
        for ln in ch.lines:
          let pfx = if ln.pid.isSome: fmt"[{ln.pid.get()}] " else: ""
          echo pfx & ln.text
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: processes
# ---------------------------------------------------------------------------

proc printProcessTreeNodes(nodes: JsonNode, indent: string) =
  if nodes.kind != JArray:
    return
  for node in nodes:
    let p = node{"process"}
    let pid = p{"pid"}.getInt(0)
    let bin = p{"binaryPath"}.getStr("")
    let cli = p{"commandLine"}.getStr("")
    let exitNode = p{"exitCode"}
    let exitStr =
      if exitNode != nil and exitNode.kind == JInt: fmt"exit={exitNode.getInt()}"
      else: "running"
    let traceNode = p{"traceId"}
    let traceStr =
      if traceNode != nil and traceNode.kind == JString and traceNode.getStr().len > 0:
        fmt" [trace:{traceNode.getStr()}]"
      else: ""
    echo fmt"{indent}[{pid}] {bin} ({exitStr}){traceStr}  {cli}"
    if node.hasKey("children"):
      printProcessTreeNodes(node["children"], indent & "  ")

proc ciProcessesCommand*(auth: MclAuthResolution,
                         runIdArg: Option[string],
                         pid: Option[int],
                         showMetrics: bool,
                         showEnv: bool,
                         asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var runId = ""
  try:
    runId = resolveActiveOrArgRunId(runIdArg)
  except ValueError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    if pid.isSome:
      let p = pid.get()
      if showEnv:
        let envJson = getProcessEnvironment(client, auth.token, runId, p)
        if asJson:
          echo pretty(envJson)
        else:
          let envId = envJson{"environmentId"}.getStr()
          echo fmt"Environment {envId} for PID {p}:"
          let vars = envJson{"variables"}
          if vars != nil and vars.kind == JObject:
            for k, v in vars.pairs:
              let valStr = v.getStr()
              echo fmt"  {k}={valStr}"
        return 0
      if showMetrics:
        let mJson = getProcessMetrics(client, auth.token, runId, p)
        if asJson:
          echo pretty(mJson)
        else:
          echo fmt"Metrics for PID {p} ({mJson.len} samples):"
          if mJson.kind == JArray:
            for sample in mJson:
              let ts = sample{"timestamp"}.getStr()
              let cpu = sample{"cpuPercent"}.getFloat()
              let memStr = formatBytesShort(sample{"memoryBytes"}.getBiggestInt())
              echo fmt"  {ts} cpu={cpu:.1f}% mem={memStr}"
        return 0
      let detail = getProcessDetail(client, auth.token, runId, p)
      if asJson:
        echo pretty(detail)
      else:
        let procNode = detail{"process"}
        let procPid = procNode{"pid"}.getInt()
        let parentPid = procNode{"parentPid"}.getInt()
        let binPath = procNode{"binaryPath"}.getStr()
        let cmdLine = procNode{"commandLine"}.getStr()
        let mCount = detail{"metricsCount"}.getInt()
        echo fmt"PID {procPid} (parent {parentPid}): {binPath}"
        echo fmt"Command: {cmdLine}"
        echo fmt"Metrics samples: {mCount}"
      return 0

    let tree = getProcessTree(client, auth.token, runId)
    if asJson:
      echo pretty(tree)
    else:
      let total = tree{"totalProcesses"}.getInt(0)
      echo fmt"Process tree for run {runId} ({total} processes):"
      printProcessTreeNodes(tree{"roots"}, "")
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: traces & download
# ---------------------------------------------------------------------------

proc ciTracesCommand*(auth: MclAuthResolution,
                      runIdArg: Option[string],
                      asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var runId = ""
  try:
    runId = resolveActiveOrArgRunId(runIdArg)
  except ValueError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let traces = listTraces(client, auth.token, runId)
    if asJson:
      var arr = newJArray()
      for t in traces:
        arr.add(traceToJson(t))
      echo pretty(%*{"runId": runId, "traces": arr})
    else:
      if traces.len == 0:
        echo "No traces recorded for this run."
      else:
        for t in traces:
          let pidPart = if t.pid.isSome: fmt" pid={t.pid.get()}" else: ""
          echo fmt"{t.id}  {t.fileName}  ({formatBytesShort(t.sizeBytes)}){pidPart}"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

proc defaultDownloadName*(serverFileName, traceId: string): string =
  ## The output name used when `-o` is not given: the server-supplied file
  ## name if it is a safe basename (`isSafeBaseName`), else
  ## `<traceId>.trace` if that is one, else "" (no safe default).
  if isSafeBaseName(serverFileName):
    return serverFileName
  let fallback = traceId & ".trace"
  if isSafeBaseName(traceId) and isSafeBaseName(fallback):
    return fallback
  ""

proc ciDownloadCommand*(auth: MclAuthResolution,
                        runId: string,
                        traceId: string,
                        outputPath: Option[string],
                        urlOnly: bool,
                        asJson: bool,
                        force = false): int =
  ## Without `-o`, the trace is saved in the current directory under the
  ## server-supplied file name when it is a safe basename (see
  ## `defaultDownloadName`), otherwise as `<traceId>.trace`. A `-o` path is
  ## used as given. An existing file is replaced only with `force`.
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let info = getTraceDownloadUrl(client, auth.token, runId, traceId)
    var savedPath = ""
    if not urlOnly:
      if outputPath.isSome and outputPath.get().len > 0:
        savedPath = outputPath.get()
        # The user chose this path; create its directory as before.
        if savedPath.parentDir().len > 0:
          createDir(savedPath.parentDir())
      else:
        savedPath = defaultDownloadName(info.fileName, traceId)
        if savedPath.len == 0:
          let err = newException(CIApiError,
            "Neither the trace's file name nor its id is usable as a local " &
            "file name; pass -o <path> to choose one.")
          err.errorCode = "unsafe_output_name"
          raise err
      downloadFromUrl(client, info.downloadUrl, savedPath, info.contentHash,
                      force = force, declaredSize = info.sizeBytes)
    if asJson:
      echo pretty(%*{
        "traceId": info.traceId,
        "runId": info.runId,
        "fileName": info.fileName,
        "sizeBytes": info.sizeBytes,
        "contentHash": info.contentHash,
        "downloadUrl": info.downloadUrl,
        "expiresAt": info.expiresAt,
        "savedPath": savedPath,
      })
    else:
      if urlOnly:
        echo info.downloadUrl
      else:
        echo fmt"Downloaded {info.fileName} ({formatBytesShort(info.sizeBytes)}) -> {savedPath}"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: cancel & retry
# ---------------------------------------------------------------------------

proc ciCancelCommand*(auth: MclAuthResolution,
                      runIdArg: Option[string],
                      asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var runId = ""
  try:
    runId = resolveActiveOrArgRunId(runIdArg)
  except ValueError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    cancelRun(client, auth.token, runId)
    if asJson:
      echo pretty(%*{"runId": runId, "status": "Canceling", "canceled": true})
    else:
      echo fmt"Cancellation requested for run {runId}."
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

proc ciRetryCommand*(auth: MclAuthResolution,
                     runId: string,
                     asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let newRun = retryRun(client, auth.token, runId)
    if asJson:
      echo pretty(runToJson(newRun))
    else:
      echo fmt"Queued retry run #{newRun.sequenceNumber}: {newRun.id} (status: {newRun.status})"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: insights
# ---------------------------------------------------------------------------

proc ciInsightsCommand*(auth: MclAuthResolution,
                        projectSlug: Option[string],
                        asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let tenantId = resolveTenantId(client, auth.token, auth.org)
    let slug = projectSlug.get("").strip()
    let data =
      if slug.len > 0: getProjectInsights(client, auth.token, tenantId, slug)
      else: getOrgInsights(client, auth.token, tenantId)
    if asJson:
      echo pretty(data)
    else:
      let s = if slug.len > 0: data{"summary"} else: data{"overall"}
      let title = if slug.len > 0: fmt"Project Insights ({slug})" else: fmt"Organization Insights ({tenantId})"
      echo title
      let iTot = s{"totalRuns"}.getInt()
      let iPass = s{"passedRuns"}.getInt()
      let iFail = s{"failedRuns"}.getInt()
      let iCanc = s{"canceledRuns"}.getInt()
      echo fmt"Total runs: {iTot}  Passed: {iPass}  Failed: {iFail}  Canceled: {iCanc}"
    return 0
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Command: token (list | create | revoke)
# ---------------------------------------------------------------------------

proc ciTokenCommand*(auth: MclAuthResolution,
                     action: string,
                     name: Option[string],
                     scopesArg: Option[string],
                     project: Option[string],
                     tokenIdArg: Option[string],
                     asJson: bool): int =
  if not auth.authenticated:
    emitUnauthenticated(auth, asJson)
    return ExitAuthRequired

  var client = initApiClient(auth.baseUrl)
  defer: client.close()
  try:
    let tenantId = resolveTenantId(client, auth.token, auth.org)
    let act = if action.strip().len == 0: "list" else: action.strip().toLowerAscii()
    let projVal = project.get("").strip()
    let projId = if isUuidLike(projVal): projVal else: ""
    let projSlug = if projVal.len > 0 and not isUuidLike(projVal): projVal else: ""
    case act
    of "list":
      let tokens = listTokens(client, auth.token, tenantId, projectId = projId, projectSlug = projSlug)
      if asJson:
        var arr = newJArray()
        for t in tokens:
          arr.add(%*{
            "tokenId": t.tokenId,
            "name": t.name,
            "projectId": t.projectId,
            "scopes": t.scopes,
            "createdAt": t.createdAt,
            "lastUsedAt": t.lastUsedAt,
            "revokedAt": t.revokedAt,
          })
        echo pretty(%*{"tenantId": tenantId, "tokens": arr})
      else:
        if tokens.len == 0:
          echo "No CI tokens found."
        else:
          for t in tokens:
            let state = if t.revokedAt.len > 0: "revoked" else: "active"
            let scopesStr = t.scopes.join(",")
            echo fmt"{t.tokenId}  {t.name:<24} [{state}] scopes={scopesStr}"
      return 0
    of "create":
      let tokName = name.get("").strip()
      if tokName.len == 0:
        stderr.writeLine("Error: --name <label> is required for 'ct ci token create'.")
        return 1
      let rawScopes = scopesArg.get("ci:write,traces:upload").split(',')
      var scopes: seq[string] = @[]
      for s in rawScopes:
        let t = s.strip()
        if t.len > 0:
          scopes.add(t)
      let created = createToken(client, auth.token, tenantId, tokName, scopes,
                                projectId = projId, projectSlug = projSlug)
      if asJson:
        echo pretty(%*{
          "tokenId": created.tokenId,
          "rawToken": created.rawToken,
          "projectId": created.projectId,
        })
      else:
        echo fmt"Created CI token {created.tokenId}"
        echo fmt"Raw token (shown once): {created.rawToken}"
      return 0
    of "revoke":
      let tokId = tokenIdArg.get("").strip()
      if tokId.len == 0:
        stderr.writeLine("Error: token ID is required for 'ct ci token revoke <token-id>'.")
        return 1
      revokeToken(client, auth.token, tenantId, tokId)
      if asJson:
        echo pretty(%*{"tokenId": tokId, "revoked": true})
      else:
        echo fmt"Revoked CI token {tokId}."
      return 0
    else:
      stderr.writeLine(fmt"Error: unknown token action '{act}'. Expected: list, create, revoke.")
      return 1
  except CIApiError as e:
    return emitApiError(e, asJson)

# ---------------------------------------------------------------------------
# Producer commands: start, attach, exec, finish, run, log
# ---------------------------------------------------------------------------

proc sayWhatMonitoringSends() =
  ## On standard error, before the first request of the run and before the
  ## command starts.
  try: stderr.writeLine(MonitorProcessesHelp)
  except IOError: discard

proc ciStartCommand*(token, baseUrl: string,
                     repo, commit, branch, baseCommit,
                     label: Option[string],
                     monitorProcesses: bool,
                     tenantId: string = "") =
  if monitorProcesses:
    sayWhatMonitoringSends()

  if hasActiveRun():
    echo "Warning: overwriting existing active CI run."
    clearState()

  let git = detectGitInfo(getCurrentDir())
  let req = CreateRunRequest(
    repositoryUrl: repo.get(git.repo),
    commitSha: commit.get(git.commit),
    branchName: branch.get(git.branch),
    baseCommitSha: baseCommit.get(""),
    label: label.get(""),
    processMonitoring: monitorProcesses,
  )

  var client = initApiClient(baseUrl)
  defer: client.close()

  let effectiveTenant =
    if tenantId.len > 0: tenantId
    else:
      try: resolveTenantId(client, token, "")
      except CIApiError: ""

  let resp = createRun(client, token, req, tenantId = effectiveTenant)
  try:
    startRun(client, token, resp.id)
  except CIApiError:
    discard

  let state = CIRunState(
    runId: resp.id,
    tenantId: if resp.tenantId.len > 0: resp.tenantId else: effectiveTenant,
    baseUrl: baseUrl,
    token: token,
    sequenceCounter: 0,
  )
  saveState(state)
  echo fmt"CI run created: {resp.id}"

proc ciAttachCommand*(token, baseUrl: string, runId: string) =
  if hasActiveRun():
    echo "Warning: overwriting existing active CI run."
    clearState()

  var client = initApiClient(baseUrl)
  defer: client.close()

  let status = getRunStatus(client, token, runId)
  echo fmt"Attaching to run {runId} (current status: {status.status})"

  if status.status != "Running":
    startRun(client, token, runId)

  let state = CIRunState(
    runId: runId,
    tenantId: status.tenantId,
    baseUrl: baseUrl,
    token: token,
    sequenceCounter: 0,
  )
  saveState(state)
  echo fmt"Attached to CI run: {runId}"

proc ciTraceFileName*(program, recordingId: string): string =
  ## The attached trace's file name: the recorded program's base name and
  ## `.zip`, when that is a safe basename (`isSafeBaseName`), else
  ## `<recordingId>.zip`.
  let stem = program.extractFilename.changeFileExt("")
  let named = stem & ".zip"
  if stem.len > 0 and isSafeBaseName(named):
    return named
  recordingId & ".zip"

proc recordingCt(): string =
  ## The `ct` that `ct ci exec --record` records with: `ct` on PATH, as
  ## `ciExecCommand` starts it, so the recording is looked up in
  ## the trace store it was written to. This `ct` when none is on PATH.
  result = findTool("ct")
  if result.len == 0:
    result = getAppFilename()

const RecordRunKeyEnv = "CODETRACER_WRAPPER_PID"
  ## The number the recorder registers its recording under in the trace store,
  ## before it starts the program. `ct record` uses its own process id when
  ## the variable is unset.

proc newRecordRunKey(): int64 =
  ## A random positive number that names one `ct ci exec --record` run in the
  ## trace store. A process id would not do: ids are reused, and the store
  ## keeps the registrations of earlier processes.
  var bytes: array[8, byte]
  if not urandom(bytes):
    raise newException(OSError, "cannot obtain random bytes for the recording's key")
  for b in bytes:
    result = (result shl 8) or int64(b)
  # Above every process id, below 2^63.
  result = (result and 0x3FFF_FFFF_FFFF_FFFF'i64) or 0x4000_0000_0000_0000'i64

const CiTokenEnv = "CODETRACER_TOKEN"
  ## The first variable `ct ci` looks for its own token in.

const MinTokenLenInside = 16
  ## A shorter token is looked for as a whole value only: inside other values an
  ## ordinary word would take variables along that have nothing to do with it.

proc isCiTokenName(name: string): bool =
  ## Windows compares the names of variables without regard to case.
  when defined(windows): cmpIgnoreCase(name, CiTokenEnv) == 0
  else: name == CiTokenEnv

proc envForRecording(runKey: int64; tokens: openArray[string]):
    tuple[env: StringTableRef, leftOut: seq[string]] =
  ## This process's environment without `ct ci`'s own token, and with `runKey`
  ## for the recorder: without `CODETRACER_TOKEN`, and without every variable
  ## whose value is one of `tokens` or contains one of at least
  ## `MinTokenLenInside` characters, such as an address with the token in it.
  ## `leftOut` names the latter. Space around a value or a token does not count,
  ## as where the token is read, and an empty value is no token.
  result.env = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if isCiTokenName(name):
      continue
    let bare = value.strip()
    var holdsToken = false
    for token in tokens:
      let own = token.strip()
      if bare.len > 0 and bare == own:
        holdsToken = true
      if own.len >= MinTokenLenInside and own in bare:
        holdsToken = true
    if holdsToken:
      result.leftOut.add(name)
    else:
      result.env[name] = value
  result.env[RecordRunKeyEnv] = $runKey

proc recordingOfRun(runKey: int64): tuple[row: JsonNode, lookupCode: int] =
  ## The trace store's row for the recording registered under `runKey`
  ## (`ct trace-metadata --record-pid`), or an empty object, and the lookup's
  ## exit code. Nothing the recorded program prints takes part in the lookup.
  result.row = newJObject()
  let (output, code) = execCmdEx(quoteShellCommand(
    [recordingCt(), "trace-metadata", "--record-pid=" & $runKey]))
  result.lookupCode = code
  if code != 0:
    return
  # The row is one line of JSON; `ct` may log other lines before it.
  for line in output.splitLines():
    if line.startsWith("{") and "\"recordingId\"" in line:
      result.row = parseJson(line)

proc attachRecordedTrace(client: ApiClient, token, runId: string,
                         runKey: int64,
                         pid, uploadDeadlineMs, answerLimitMs: int) =
  ## `ct ci exec --record`'s second half: the recording this run made (the
  ## one registered under `runKey`) is zipped from its trace-store folder, the
  ## layout `ct import` unpacks, and attached to the CI run with `pid`, the
  ## one the run's log lines carry (`uploadTrace`: SHA-256 registered,
  ## presigned PUT, confirmed). `uploadDeadlineMs` limits the PUT; 0 is the
  ## limit for the archive's size. `answerLimitMs` limits the other two; 0 is
  ## `AnswerLimitMs`. The archive is written to a new folder only
  ## the current user can enter, which is removed afterwards (a signal that
  ## ends this process leaves it behind). A failure is reported and leaves the
  ## run's own result alone.
  var workDir = ""
  try:
    let (row, lookupCode) = recordingOfRun(runKey)
    if lookupCode != 0:
      echo fmt"Warning: the recording could not be looked up (ct trace-metadata exited with code {lookupCode}); no trace was attached to the run."
      return
    let recordingId = row{"recordingId"}.getStr("")
    if recordingId.len == 0:
      echo "Warning: ct record registered no recording for this command; no trace was attached to the run."
      return
    let folder = row{"outputFolder"}.getStr("")
    if folder.len == 0 or not dirExists(folder):
      echo fmt"Warning: the folder of recording {recordingId} is missing; no trace was attached to the run."
      return
    workDir = newPrivateTempDir("ct-ci-trace-")
    let zipPath = workDir / "trace.zip"
    zipFolder(folder, zipPath, storeOnly = true)
    let fileName = ciTraceFileName(row{"program"}.getStr(""), recordingId)
    let reg = uploadTrace(client, token, runId, recordingId, fileName,
                          zipPath, pid, uploadDeadlineMs, answerLimitMs)
    echo fmt"Trace {fileName} attached to the CI run (trace {reg.traceId})"
  except CatchableError as e:
    echo "Warning: could not attach the recorded trace to the run: " & e.msg
  finally:
    if workDir.len > 0:
      try:
        removeDir(workDir)
      except CatchableError as e:
        echo "Warning: could not remove " & workDir & ": " & e.msg

proc ciExecCommand*(token, baseUrl: string, program: string,
                    args: seq[string], record: bool,
                    monitorProcesses: bool = false,
                    uploadDeadlineMs = 0,
                    answerLimitMs = 0, silencePauseMs = SilencePauseMs;
                    monitoringAnnounced = false): int =
  ## ``monitoringAnnounced``: the caller has said already what monitoring sends.
  var state = loadState()
  if monitorProcesses and not monitoringAnnounced:
    sayWhatMonitoringSends()
  var client = initApiClient(baseUrl)
  defer: client.close()

  let actualProgram = if record: "ct" else: program
  let actualArgs = if record: @["record", program] & args else: args

  let recordRunKey = if record: newRecordRunKey() else: 0'i64
  # Without `record`, nil: the command gets this process's whole environment.
  var commandEnv: StringTableRef
  if record:
    # `state.token` is the one `ct ci start` or `attach` saved. It can be
    # another than this step's.
    let (env, leftOut) = envForRecording(recordRunKey, [token, state.token])
    commandEnv = env
    if leftOut.len > 0:
      echo "Not passed to the recorded command, because the value holds ct ci's token: " &
        leftOut.join(", ")

  let process = startProcess(commandToStart(actualProgram), args = actualArgs,
                             env = commandEnv,
                             options = CommandStartOptions + {poStdErrToStdOut})
  let pid = processID(process)
  let startTime = epochTime()

  var bpfMon: BPFMonitor
  when defined(linux):
    var nativeMon: NativeBPFMonitor
  var bpfActive = false
  var useNativeBpf = false

  if monitorProcesses:
    when defined(linux):
      let objPath = defaultBpfObjectPath()
      if objPath.len > 0:
        let nativeCap = detectNativeBPFCapability(objPath)
        if nativeCap == nbpfAvailable:
          try:
            nativeMon = startNativeMonitor(pid, objPath)
            useNativeBpf = true
            bpfActive = true
            echo fmt"Native BPF process monitor started (root PID: {pid})"
          except OSError as e:
            echo fmt"Warning: native BPF failed: {e.msg}. Trying bpftrace fallback..."

    if not bpfActive:
      let cap = detectBPFCapability()
      case cap
      of bpfAvailable:
        let scriptPath = findBPFTraceScript()
        if scriptPath.len == 0:
          echo "Warning: bpftrace-collection.bt script not found. Process monitoring disabled."
        else:
          try:
            bpfMon = startMonitor(pid, scriptPath)
            bpfActive = true
            echo fmt"BPF process monitor started via bpftrace (root PID: {pid})"
          except CatchableError as e:
            echo fmt"Warning: failed to start bpftrace: {e.msg}. Process monitoring disabled."
      of bpfNoBinary:
        echo "Warning: bpftrace not found in PATH. Process monitoring disabled."
      of bpfNoPermission:
        echo "Warning: passwordless sudo for bpftrace unavailable. Process monitoring disabled."
      of bpfUnsupported:
        echo "Warning: BPF not supported on this system. Process monitoring disabled."

  var lastBpfPollTime = epochTime()
  var buffer: seq[LogLine] = @[]
  var lastFlushTime = epochTime()
  var lastCancelCheckTime = epochTime()
  var cancelled = false

  # When the CI service last left a request unanswered while the command ran;
  # 0 when it answers. It is then not asked again for `silencePauseMs`, so that
  # the command does not wait for it over and over.
  var unansweredAt = 0.0

  proc pausing(): bool =
    unansweredAt > 0 and
      epochTime() - unansweredAt < silencePauseMs.float / 1000.0

  proc noteAnswer(answered: bool) =
    if answered:
      unansweredAt = 0.0
      return
    if unansweredAt == 0.0:
      echo fmt"Warning: the CI service does not answer. It is asked again after {silencePauseMs div 1000} s; until then the command's output is not sent and a cancellation is not noticed."
    unansweredAt = epochTime()

  proc flushBuffer(isFinal: bool) =
    if buffer.len == 0 and not isFinal:
      return
    if pausing() and not isFinal:
      buffer.setLen(0)
      lastFlushTime = epochTime()
      return
    state.sequenceCounter += 1
    try:
      appendLogs(client, token, state.runId, buffer, state.sequenceCounter,
                 isFinal, answerLimitMs)
      if not isFinal:
        noteAnswer(true)
    except CIApiError as e:
      if not isFinal:
        noteAnswer(e.errorCode != AnswerTimedOut)
      echo fmt"Warning: failed to stream logs (seq {state.sequenceCounter}): {e.msg}"
    buffer.setLen(0)
    lastFlushTime = epochTime()
    saveState(state)

  proc checkCancellation(commandEnded = false) =
    try:
      let runStatus = getRunStatus(client, token, state.runId,
        if answerLimitMs > 0: answerLimitMs else: AnswerLimitMs)
      if runStatus.status in ["Canceled", "Canceling", "Cancelled"]:
        cancelled = true
      if not commandEnded:
        noteAnswer(true)
    except CIApiError as e:
      if not commandEnded:
        noteAnswer(e.errorCode != AnswerTimedOut)
    lastCancelCheckTime = epochTime()

  proc pollAndFlushBpf() =
    if not bpfActive:
      return
    if useNativeBpf:
      when defined(linux):
        pollNativeEvents(nativeMon)
        if hasPendingEvents(nativeMon) and not pausing():
          noteAnswer(flushEvents(nativeMon, client, token, state.runId, answerLimitMs))
    else:
      pollEvents(bpfMon)
      if hasPendingEvents(bpfMon) and not pausing():
        noteAnswer(flushEvents(bpfMon, client, token, state.runId, answerLimitMs))
    lastBpfPollTime = epochTime()

  let outputStream = outputStream(process)
  while true:
    if not pausing() and
       epochTime() - lastCancelCheckTime >= (CancelPollIntervalMs.float / 1000.0):
      checkCancellation()
      if cancelled:
        echo "Run cancelled by server. Terminating child process..."
        when defined(posix):
          discard posix.kill(pid.cint, SIGTERM)
          sleep(TermGracePeriodMs)
          if running(process):
            discard posix.kill(pid.cint, SIGKILL)
        else:
          terminate(process)
        break

    if outputStream.atEnd():
      break

    var line: string
    try:
      if not outputStream.readLine(line):
        break
    except IOError:
      break

    echo line
    buffer.add(LogLine(
      timestamp: isoTimestamp(),
      stream: "stdout",
      pid: some(pid),
      text: line,
    ))

    let nowTs = epochTime()
    if buffer.len >= LogFlushMaxLines or
       (nowTs - lastFlushTime) >= (LogFlushIntervalMs.float / 1000.0):
      flushBuffer(isFinal = false)

    if bpfActive and (nowTs - lastBpfPollTime) >= 1.0:
      pollAndFlushBpf()

  let exitCode = waitForExit(process)
  close(process)
  let durationSeconds = epochTime() - startTime
  flushBuffer(isFinal = true)

  if bpfActive:
    if useNativeBpf:
      when defined(linux):
        stopNativeMonitor(nativeMon)
        if hasPendingEvents(nativeMon):
          flushEvents(nativeMon, client, token, state.runId, answerLimitMs)
    else:
      stopMonitor(bpfMon)
      if hasPendingEvents(bpfMon):
        flushEvents(bpfMon, client, token, state.runId, answerLimitMs)
    echo "BPF process monitor stopped."

  const NotAttached = "The run was cancelled; no trace was attached to it."
  if cancelled:
    echo "Child process terminated due to cancellation."
    if record:
      echo NotAttached
  else:
    echo fmt"Command exited with code {exitCode} in {durationSeconds:.1f}s"
    if record:
      # The loop above asks only every `CancelPollIntervalMs`.
      checkCancellation(commandEnded = true)
      if cancelled:
        echo NotAttached
      else:
        attachRecordedTrace(client, token, state.runId, recordRunKey, pid,
                            uploadDeadlineMs, answerLimitMs)

  return exitCode

proc ciFinishCommand*(token, baseUrl: string,
                      statusOverride: Option[string],
                      exitCode: int = 0,
                      durationSeconds: float = 0.0) =
  let state = loadState()
  var client = initApiClient(baseUrl)
  defer: client.close()

  let status = if statusOverride.isSome and statusOverride.get.len > 0:
      statusOverride.get
    else:
      inferStatus(exitCode)

  completeRun(client, token, state.runId, status, exitCode, durationSeconds)
  clearState()
  echo fmt"CI run {state.runId} completed with status: {status}"

proc ciRunCommand*(token, baseUrl: string,
                   repo, commit, branch, baseCommit,
                   label: Option[string],
                   monitorProcesses: bool,
                   record: bool,
                   program: string, args: seq[string],
                   tenantId: string = "") =
  let startTime = epochTime()
  ciStartCommand(token, baseUrl, repo, commit, branch, baseCommit, label,
                 monitorProcesses, tenantId = tenantId)

  var exitCode = 1
  try:
    exitCode = ciExecCommand(token, baseUrl, program, args, record,
                             monitorProcesses, monitoringAnnounced = true)
  except CatchableError as e:
    echo fmt"Error during exec: {e.msg}"
    exitCode = 1

  let durationSeconds = epochTime() - startTime
  try:
    ciFinishCommand(token, baseUrl, none(string), exitCode, durationSeconds)
  except CatchableError as e:
    echo fmt"Error finishing run: {e.msg}"

  if exitCode != 0:
    quit(exitCodeToQuitWith(exitCode))

proc ciLogCommand*(token, baseUrl: string, message: string) =
  var state = loadState()
  var client = initApiClient(baseUrl)
  defer: client.close()

  state.sequenceCounter += 1
  let lines = @[LogLine(
    timestamp: isoTimestamp(),
    stream: "stdout",
    text: message,
  )]
  appendLogs(client, token, state.runId, lines, state.sequenceCounter, isFinal = false)
  saveState(state)
  echo "Log line appended."
