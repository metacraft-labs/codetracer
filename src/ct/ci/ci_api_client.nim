## CI-specific API client for the CodeTracer CI backend (`/api/v1`).
##
## Wraps `ApiClient` from `../online_sharing/api_client.nim` and exposes
## complete parity with every CodeTracer CI web UI capability:
##   - Identity & orgs: `GET /api/v1/me`, `GET /api/v1/tenants`
##   - Projects & insights: `GET/POST /api/v1/tenants/{tenantId}/projects`,
##     `GET/PATCH .../projects/{slugOrId}`, `GET .../projects/{slugOrId}/insights`,
##     `GET /api/v1/tenants/{tenantId}/insights`
##   - CI runs: `POST/GET /api/v1/tenants/{tenantId}/ci/runs`,
##     `GET /api/v1/ci/runs/{runId}`, `POST .../start|complete|cancel|retry`
##   - Logs: `POST/GET /api/v1/ci/runs/{runId}/logs` (JSON + SSE streaming),
##     `GET .../logs/raw`, `GET .../processes/{pid}/logs`
##   - Processes: `POST/GET /api/v1/ci/runs/{runId}/processes`,
##     `GET .../processes/{pid}`, `GET .../processes/{pid}/metrics`,
##     `GET .../processes/{pid}/environment`
##   - Traces: `POST/GET /api/v1/ci/runs/{runId}/traces`,
##     `POST .../traces/{traceId}/confirm`,
##     `GET .../traces/{traceId}/download-url`
##   - CI tokens: `GET/POST/DELETE /api/v1/tenants/{tenantId}/ci/tokens`
##
## Authentication sends `Authorization: Bearer <token>` using `mcl login`
## credentials (or a `ct_ci_*` runner token for pipeline producer steps).

import std/[asyncdispatch, base64, httpclient, json, monotimes, net, options, os, streams,
            strformat, strutils, tables, times, uri]
from std/asyncnet import AsyncSocket, close, recvLine, send, wrapConnectedSocket
import nimcrypto/[sha2, hash]
import ../online_sharing/api_client
import ../utilities/bounded_http
import ci_safe_file
import ../../common/tls_peer_name

type
  CreateRunRequest* = object
    repositoryUrl*: string
    commitSha*: string
    branchName*: string
    baseCommitSha*: string
    label*: string
    processMonitoring*: bool

  CreateRunResponse* = object
    id*: string
    tenantId*: string
    projectId*: string
    sequenceNumber*: int
    status*: string

  CIRunStatus* = object
    ## Full run detail returned by `GET /api/v1/ci/runs/{runId}` and list items.
    id*: string
    tenantId*: string
    projectId*: string
    status*: string
    label*: string
    repositoryUrl*: string
    commitSha*: string
    baseCommitSha*: string
    branchName*: string
    sequenceNumber*: int
    processMonitoring*: bool
    osInfo*: string
    cpuModel*: string
    queuedAt*: string
    startedAt*: string
    finishedAt*: string
    durationSeconds*: Option[int]
    exitCode*: Option[int]
    createdAt*: string

  CIRunListResponse* = object
    items*: seq[CIRunStatus]
    totalCount*: int
    page*: int
    pageSize*: int

  CITenantInfo* = object
    tenantId*: string
    displayName*: string
    slug*: string
    role*: string

  CIMeInfo* = object
    userId*: string
    email*: string
    displayName*: string
    authScheme*: string
    tenants*: seq[CITenantInfo]

  CIProjectLastRun* = object
    sequenceNumber*: int
    runId*: string
    status*: string
    branchName*: string
    headCommitSha*: string
    queuedAt*: string

  CIProjectInfo* = object
    id*: string
    slug*: string
    displayName*: string
    repositoryUrl*: string
    defaultBranch*: string
    isRegistered*: bool
    runCount*: int
    lastRun*: Option[CIProjectLastRun]

  LogLine* = object
    timestamp*: string
    stream*: string
    pid*: Option[int]
    text*: string

  LogChunk* = object
    sequence*: int
    lines*: seq[LogLine]

  GetLogsResult* = object
    chunks*: seq[LogChunk]
    nextSequence*: int
    isFinal*: bool

  ProcessStartEvent* = object
    pid*: int
    parentPid*: int
    binaryPath*: string
    commandLine*: string
    workingDirectory*: string
    environmentId*: string
    startedAt*: string

  ProcessExitEvent* = object
    pid*: int
    exitCode*: int
    exitedAt*: string
    maxMemoryBytes*: int64
    totalNetRecvBytes*: int64
    totalNetSendBytes*: int64
    totalDiskReadBytes*: int64
    totalDiskWriteBytes*: int64
    cpuTimeNs*: int64

  ProcessMetricsEvent* = object
    pid*: int
    timestamp*: string
    cpuPercent*: float
    memoryBytes*: int64
    diskReadBytes*: int64
    diskWriteBytes*: int64
    netSendBytes*: int64
    netRecvBytes*: int64

  ProcessEnvironment* = object
    id*: string
    variables*: seq[tuple[key: string, value: string]]

  CIRunTraceInfo* = object
    id*: string
    runId*: string
    tenantId*: string
    pid*: Option[int]
    fileName*: string
    sizeBytes*: int64
    s3Key*: string
    contentHash*: string
    uploadedAt*: string

  CITraceUploadRegistration* = object
    ## Result of registering a trace: the server-assigned trace id and the
    ## presigned URL (with its ISO-8601 expiry) to PUT the bytes to.
    traceId*: string
    uploadUrl*: string
    uploadUrlExpiresAt*: string
    uploadHeaders*: seq[(string, string)]
      ## The headers the presigned PUT is signed with, names as the server
      ## gave them (`Content-Length`, `x-amz-checksum-sha256`).

  CITraceDownloadInfo* = object
    traceId*: string
    runId*: string
    fileName*: string
    sizeBytes*: int64
    contentHash*: string
    downloadUrl*: string
    expiresAt*: string

  CIApiTokenMeta* = object
    tokenId*: string
    name*: string
    projectId*: string
    scopes*: seq[string]
    createdAt*: string
    lastUsedAt*: string
    revokedAt*: string

  CICreatedToken* = object
    tokenId*: string
    rawToken*: string
    projectId*: string

  CIApiError* = object of CatchableError
    statusCode*: int
    errorCode*: string
    responseBody*: string

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

const
  MaxRetries = 3
  InitialBackoffMs = 500
  MaxBackoffMs = 15_000

proc ciHeaders(token: string, accept = "application/json"): HttpHeaders =
  var pairs = @[
    ("Content-Type", "application/json"),
    ("Accept", accept),
  ]
  if token.len > 0:
    pairs.add(("Authorization", "Bearer " & token))
  newHttpHeaders(pairs)

proc extractProblemCode(body: string): string =
  if body.len == 0:
    return ""
  try:
    let j = parseJson(body)
    if j.kind == JObject:
      return j{"code"}.getStr("")
  except CatchableError:
    discard
  return ""

proc newClientSideError(msg, code: string): ref CIApiError =
  result = newException(CIApiError, msg)
  result.statusCode = 0
  result.errorCode = code

proc newStatusError(code: int, status, body, context: string): ref CIApiError =
  result = newException(CIApiError, fmt"CI API error: {status}" &
    (if body.len > 0: " -- " & body else: "") &
    " (during " & context & ")")
  result.statusCode = code
  result.errorCode = extractProblemCode(body)
  result.responseBody = body

proc ensureCISuccess(response: Response, context: string) =
  let code = response.code.int
  if code < 200 or code >= 300:
    raise newStatusError(code, response.status, response.body, context)

template withRetry(retryContext: string, body: untyped) =
  var backoffMs = InitialBackoffMs
  for attempt in 0 .. MaxRetries:
    try:
      body
      break
    except CIApiError:
      raise
    except CatchableError as e:
      if attempt == MaxRetries:
        let err = newException(CIApiError,
          "CI API call failed after " & $(MaxRetries + 1) &
          " attempts (" & retryContext & "): " & e.msg)
        err.statusCode = 0
        err.errorCode = "transport_error"
        raise err
      let sleepMs = min(backoffMs, MaxBackoffMs)
      sleep(sleepMs)
      backoffMs = backoffMs * 2

const
  AnswerLimitMs* = 60_000
    ## How long `ct` waits for one answer of the CI service that the end of a
    ## command depends on.
  AnswerTimedOut* = "answer_timed_out"
    ## The error code when there was none by then.

proc orDefaultLimit(limitMs: int): int =
  if limitMs > 0: limitMs else: AnswerLimitMs

template withRetryWithin(retryContext: string, limitMs: int,
                         leftMs, body: untyped) =
  ## `withRetry` whose attempts and pauses together take at most `limitMs`.
  ## `body` finds the time it has in `leftMs` and passes it to
  ## `boundedAnswer`. An attempt that used it up is not made again.
  let endsAt = getMonoTime() + initDuration(milliseconds = limitMs)
  var backoffMs = InitialBackoffMs
  for attempt in 0 .. MaxRetries:
    let leftMs = max(1, (endsAt - getMonoTime()).inMilliseconds.int)
    try:
      body
      break
    except CIApiError:
      raise
    except CatchableError as e:
      if e of DownloadRefused and (ref DownloadRefused)(e).refusal == drTimeout:
        raise newClientSideError("The CI service did not answer within " &
          $(limitMs div 1000) & " s (" & retryContext & ").", AnswerTimedOut)
      let pauseMs = min(backoffMs, MaxBackoffMs)
      if attempt == MaxRetries or
         (endsAt - getMonoTime()).inMilliseconds.int <= pauseMs:
        # The first line only: a debug build appends the stack trace.
        raise newClientSideError("CI API call failed after " & $(attempt + 1) &
          " attempts (" & retryContext & "): " & e.msg.split('\n')[0],
          "transport_error")
      sleep(pauseMs)
      backoffMs = backoffMs * 2

proc boundedAnswer(client: ApiClient, token, path: string,
                   httpMethod: HttpMethod, body, context: string,
                   leftMs: int): string =
  ## The body of the CI service's 2xx answer to one request, on a connection
  ## of its own. `leftMs` counts from the connection to the last byte; only
  ## the lookup of the host's name is not ended by it
  ## (`boundedRequestAsync`). Any other status raises `CIApiError`.
  let answer = waitFor boundedRequestAsync(client.baseApiUrl & path,
    MaxApiAnswerBytes, httpMethod = httpMethod, body = body,
    headers = ciHeaders(token), deadlineMs = leftMs)
  if answer.code < 200 or answer.code >= 300:
    raise newStatusError(answer.code, answer.status, answer.body, context)
  answer.body

proc buildQuery(params: openArray[(string, string)]): string =
  var parts: seq[string] = @[]
  for (k, v) in params:
    if v.len > 0:
      parts.add(encodeUrl(k) & "=" & encodeUrl(v))
  if parts.len > 0: "?" & parts.join("&") else: ""

proc optIntField(j: JsonNode, key: string): Option[int] =
  if j.kind == JObject and j.hasKey(key) and j[key].kind == JInt:
    return some(j[key].getInt())
  none(int)

proc strField(j: JsonNode, keys: openArray[string], default = ""): string =
  if j.kind != JObject:
    return default
  for k in keys:
    if j.hasKey(k) and j[k].kind == JString:
      return j[k].getStr()
  default

proc parseCIRunJson*(j: JsonNode): CIRunStatus =
  let queued = strField(j, ["queuedAt", "createdAt"])
  CIRunStatus(
    id: strField(j, ["runId", "id"]),
    tenantId: strField(j, ["tenantId"]),
    projectId: strField(j, ["projectId"]),
    status: strField(j, ["status"]),
    label: strField(j, ["label"]),
    repositoryUrl: strField(j, ["repositoryUrl"]),
    commitSha: strField(j, ["headCommitSha", "commitSha"]),
    baseCommitSha: strField(j, ["baseCommitSha"]),
    branchName: strField(j, ["branchName"]),
    sequenceNumber: j{"sequenceNumber"}.getInt(0),
    processMonitoring: j{"processMonitoring"}.getBool(false),
    osInfo: strField(j, ["osInfo"]),
    cpuModel: strField(j, ["cpuModel"]),
    queuedAt: queued,
    startedAt: strField(j, ["startedAt"]),
    finishedAt: strField(j, ["finishedAt"]),
    durationSeconds: optIntField(j, "durationSeconds"),
    exitCode: optIntField(j, "exitCode"),
    createdAt: queued,
  )

proc parseProjectJson*(j: JsonNode): CIProjectInfo =
  var lastRun = none(CIProjectLastRun)
  if j.hasKey("lastRun") and j["lastRun"].kind == JObject:
    let lr = j["lastRun"]
    lastRun = some(CIProjectLastRun(
      sequenceNumber: lr{"sequenceNumber"}.getInt(0),
      runId: strField(lr, ["runId", "id"]),
      status: strField(lr, ["status"]),
      branchName: strField(lr, ["branchName"]),
      headCommitSha: strField(lr, ["headCommitSha", "commitSha"]),
      queuedAt: strField(lr, ["queuedAt"]),
    ))
  CIProjectInfo(
    id: strField(j, ["id", "projectId"]),
    slug: strField(j, ["slug"]),
    displayName: strField(j, ["displayName"]),
    repositoryUrl: strField(j, ["repositoryUrl"]),
    defaultBranch: strField(j, ["defaultBranch"]),
    isRegistered: j{"isRegistered"}.getBool(false),
    runCount: j{"runCount"}.getInt(0),
    lastRun: lastRun,
  )

proc isUuidLike*(s: string): bool =
  let t = s.strip()
  if t.len != 36:
    return false
  for idx in [8, 13, 18, 23]:
    if t[idx] != '-':
      return false
  for i, ch in t:
    if i in [8, 13, 18, 23]:
      continue
    if ch notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return false
  true

# ---------------------------------------------------------------------------
# Identity & Organizations
# ---------------------------------------------------------------------------

proc getMe*(client: ApiClient, token: string): CIMeInfo =
  ## GET /api/v1/me -- verify authenticated user and tenant memberships.
  withRetry("getMe"):
    let url = client.baseApiUrl & "me"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getMe")
    let j = parseJson(response.body)
    var tenants: seq[CITenantInfo] = @[]
    if j.hasKey("tenants") and j["tenants"].kind == JArray:
      for t in j["tenants"]:
        tenants.add(CITenantInfo(
          tenantId: strField(t, ["tenantId", "id"]),
          displayName: strField(t, ["displayName"]),
          slug: strField(t, ["slug"]),
          role: strField(t, ["role"]),
        ))
    result = CIMeInfo(
      userId: strField(j, ["userId"]),
      email: strField(j, ["email"]),
      displayName: strField(j, ["displayName"]),
      authScheme: strField(j, ["authScheme"]),
      tenants: tenants,
    )

proc listTenants*(client: ApiClient, token: string): seq[CITenantInfo] =
  ## GET /api/v1/tenants -- list caller's organizations.
  withRetry("listTenants"):
    let url = client.baseApiUrl & "tenants"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "listTenants")
    let j = parseJson(response.body)
    result = @[]
    let arr = if j.kind == JArray: j elif j.hasKey("tenants"): j["tenants"] else: newJArray()
    for t in arr:
      result.add(CITenantInfo(
        tenantId: strField(t, ["tenantId", "id"]),
        displayName: strField(t, ["displayName"]),
        slug: strField(t, ["slug"]),
        role: strField(t, ["role"]),
      ))

proc resolveTenantId*(client: ApiClient, token: string, orgOrId: string): string =
  ## Resolves an organization slug or UUID to a tenant UUID. If `orgOrId` is
  ## empty, uses the caller's first organization.
  let trimmed = orgOrId.strip()
  if isUuidLike(trimmed):
    return trimmed
  let tenants = listTenants(client, token)
  if tenants.len == 0:
    let err = newException(CIApiError, "No organizations found for the authenticated account.")
    err.statusCode = 404
    err.errorCode = "no_organizations"
    raise err
  if trimmed.len == 0:
    return tenants[0].tenantId
  for t in tenants:
    if cmpIgnoreCase(t.slug, trimmed) == 0 or cmpIgnoreCase(t.displayName, trimmed) == 0:
      return t.tenantId
  let err = newException(CIApiError, fmt"Organization '{trimmed}' not found.")
  err.statusCode = 404
  err.errorCode = "organization_not_found"
  raise err

# ---------------------------------------------------------------------------
# Projects & Insights
# ---------------------------------------------------------------------------

proc listProjects*(client: ApiClient, token, tenantId: string): seq[CIProjectInfo] =
  ## GET /api/v1/tenants/{tenantId}/projects
  withRetry("listProjects"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/projects"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "listProjects")
    let j = parseJson(response.body)
    result = @[]
    let arr = if j.hasKey("items") and j["items"].kind == JArray: j["items"] else: newJArray()
    for item in arr:
      result.add(parseProjectJson(item))

proc getProject*(client: ApiClient, token, tenantId, slugOrId: string): JsonNode =
  ## GET /api/v1/tenants/{tenantId}/projects/{slugOrId}
  withRetry("getProject"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/projects/{encodeUrl(slugOrId)}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProject")
    result = parseJson(response.body)

proc createProject*(client: ApiClient, token, tenantId, repositoryUrl: string,
                    displayName = "", defaultBranch = "",
                    createToken = false): JsonNode =
  ## POST /api/v1/tenants/{tenantId}/projects
  withRetry("createProject"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/projects"
    var payload = %*{
      "repositoryUrl": repositoryUrl,
      "createToken": createToken,
    }
    if displayName.len > 0:
      payload["displayName"] = %displayName
    if defaultBranch.len > 0:
      payload["defaultBranch"] = %defaultBranch
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = $payload)
    ensureCISuccess(response, "createProject")
    result = parseJson(response.body)

proc updateProject*(client: ApiClient, token, tenantId, slugOrId: string,
                    displayName = "", defaultBranch = ""): JsonNode =
  ## PATCH /api/v1/tenants/{tenantId}/projects/{slugOrId}
  withRetry("updateProject"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/projects/{encodeUrl(slugOrId)}"
    var payload = newJObject()
    if displayName.len > 0:
      payload["displayName"] = %displayName
    if defaultBranch.len > 0:
      payload["defaultBranch"] = %defaultBranch
    let response = client.httpClient.request(
      url, httpMethod = HttpPatch, headers = ciHeaders(token), body = $payload)
    ensureCISuccess(response, "updateProject")
    result = parseJson(response.body)

proc getProjectInsights*(client: ApiClient, token, tenantId, slugOrId: string): JsonNode =
  ## GET /api/v1/tenants/{tenantId}/projects/{slugOrId}/insights
  withRetry("getProjectInsights"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/projects/{encodeUrl(slugOrId)}/insights"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProjectInsights")
    result = parseJson(response.body)

proc getOrgInsights*(client: ApiClient, token, tenantId: string): JsonNode =
  ## GET /api/v1/tenants/{tenantId}/insights
  withRetry("getOrgInsights"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/insights"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getOrgInsights")
    result = parseJson(response.body)

# ---------------------------------------------------------------------------
# CI Run lifecycle & query endpoints
# ---------------------------------------------------------------------------

proc createRun*(client: ApiClient, token: string,
                req: CreateRunRequest,
                tenantId: string = ""): CreateRunResponse =
  ## POST /api/v1/tenants/{tenantId}/ci/runs (or legacy /api/v1/ci/runs if tenantId empty).
  withRetry("createRun"):
    let url =
      if tenantId.len > 0: client.baseApiUrl & fmt"tenants/{tenantId}/ci/runs"
      else: client.baseApiUrl & "ci/runs"
    let reqBody = $ %*{
      "repositoryUrl": req.repositoryUrl,
      "headCommitSha": req.commitSha,
      "commitSha": req.commitSha,
      "branchName": req.branchName,
      "baseCommitSha": req.baseCommitSha,
      "label": req.label,
      "processMonitoring": req.processMonitoring,
    }
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = reqBody)
    ensureCISuccess(response, "createRun")
    let j = parseJson(response.body)
    result = CreateRunResponse(
      id: strField(j, ["runId", "id"]),
      tenantId: strField(j, ["tenantId"]),
      projectId: strField(j, ["projectId"]),
      sequenceNumber: j{"sequenceNumber"}.getInt(0),
      status: strField(j, ["status"], "Queued"),
    )

proc listRuns*(client: ApiClient, token, tenantId: string,
               status = "", branch = "", repository = "",
               projectId = "", projectSlug = "", search = "",
               page = 1, pageSize = 50): CIRunListResponse =
  ## GET /api/v1/tenants/{tenantId}/ci/runs
  withRetry("listRuns"):
    let qs = buildQuery([
      ("status", status),
      ("branch", branch),
      ("repository", repository),
      ("projectId", projectId),
      ("projectSlug", projectSlug),
      ("search", search),
      ("page", $page),
      ("pageSize", $pageSize),
    ])
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/ci/runs{qs}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "listRuns")
    let j = parseJson(response.body)
    var items: seq[CIRunStatus] = @[]
    if j.hasKey("items") and j["items"].kind == JArray:
      for it in j["items"]:
        items.add(parseCIRunJson(it))
    result = CIRunListResponse(
      items: items,
      totalCount: j{"totalCount"}.getInt(items.len),
      page: j{"page"}.getInt(page),
      pageSize: j{"pageSize"}.getInt(pageSize),
    )

proc startRun*(client: ApiClient, token: string, runId: string,
               osInfo = "", cpuModel = "") =
  ## POST /api/v1/ci/runs/{runId}/start -- transition run to Running.
  withRetry("startRun"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/start"
    let nowIso = now().utc().format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
    var payload = %*{"startedAt": nowIso}
    if osInfo.len > 0:
      payload["osInfo"] = %osInfo
    if cpuModel.len > 0:
      payload["cpuModel"] = %cpuModel
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = $payload)
    ensureCISuccess(response, "startRun")

proc normalizeTerminalStatus(status: string): string =
  case status.toLowerAscii()
  of "passed", "succeeded", "success": "Succeeded"
  of "failed", "error", "failure": "Failed"
  of "canceled", "cancelled": "Canceled"
  else: status

proc completeRun*(client: ApiClient, token: string, runId: string,
                  status: string, exitCode: int,
                  durationSeconds: float, limitMs = 0) =
  ## POST /api/v1/ci/runs/{runId}/complete -- mark run as completed.
  ## `limitMs` is `appendLogs`'s.
  withRetryWithin("completeRun", limitMs.orDefaultLimit, leftMs):
    let nowIso = now().utc().format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
    let reqBody = $ %*{
      "status": normalizeTerminalStatus(status),
      "finishedAt": nowIso,
      "exitCode": exitCode,
      "durationSeconds": int(durationSeconds),
    }
    discard client.boundedAnswer(token, fmt"ci/runs/{runId}/complete", HttpPost,
      reqBody, "completeRun", leftMs)

proc cancelRun*(client: ApiClient, token: string, runId: string) =
  ## POST /api/v1/ci/runs/{runId}/cancel -- request run cancellation.
  withRetry("cancelRun"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/cancel"
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = "{}")
    ensureCISuccess(response, "cancelRun")

proc retryRun*(client: ApiClient, token: string, runId: string): CIRunStatus =
  ## POST /api/v1/ci/runs/{runId}/retry -- queue a fresh run cloning this run.
  withRetry("retryRun"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/retry"
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = "{}")
    ensureCISuccess(response, "retryRun")
    result = parseCIRunJson(parseJson(response.body))

proc getRunStatus*(client: ApiClient, token: string,
                   runId: string, limitMs = 0): CIRunStatus =
  ## GET /api/v1/ci/runs/{runId} -- retrieve run details. With `limitMs` it
  ## raises `CIApiError` when there is no answer by then.
  if limitMs > 0:
    withRetryWithin("getRunStatus", limitMs, leftMs):
      result = parseCIRunJson(parseJson(client.boundedAnswer(
        token, fmt"ci/runs/{runId}", HttpGet, "", "getRunStatus", leftMs)))
    return
  withRetry("getRunStatus"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getRunStatus")
    result = parseCIRunJson(parseJson(response.body))

# ---------------------------------------------------------------------------
# Logs (append, JSON pagination, raw text, SSE live streaming)
# ---------------------------------------------------------------------------

proc appendLogs*(client: ApiClient, token: string, runId: string,
                 lines: seq[LogLine], sequence: int,
                 isFinal: bool, limitMs = 0) =
  ## POST /api/v1/ci/runs/{runId}/logs -- append a chunk of log lines.
  ## Raises `CIApiError` when there is no answer within `limitMs`
  ## (0: `AnswerLimitMs`).
  withRetryWithin("appendLogs", limitMs.orDefaultLimit, leftMs):
    var jsonLines = newJArray()
    for line in lines:
      let streamVal =
        if line.stream == "stderr": "stderr"
        else: "stdout"
      var obj = %*{
        "ts": line.timestamp,
        "stream": streamVal,
        "text": line.text,
      }
      if line.pid.isSome:
        obj["pid"] = %line.pid.get()
      jsonLines.add(obj)
    let reqBody = $ %*{
      "lines": jsonLines,
      "sequence": sequence,
      "isFinal": isFinal,
    }
    discard client.boundedAnswer(token, fmt"ci/runs/{runId}/logs", HttpPost,
      reqBody, "appendLogs", leftMs)

proc getLogs*(client: ApiClient, token, runId: string,
              afterSequence = 0, limit = 100,
              pid = none(int), stream = ""): GetLogsResult =
  ## GET /api/v1/ci/runs/{runId}/logs (JSON pagination mode, optional pid/stream filters).
  withRetry("getLogs"):
    let qs = buildQuery([
      ("afterSequence", $afterSequence),
      ("limit", $limit),
      ("pid", if pid.isSome: $pid.get() else: ""),
      ("stream", stream),
    ])
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/logs{qs}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getLogs")
    let j = parseJson(response.body)
    var chunks: seq[LogChunk] = @[]
    if j.hasKey("chunks") and j["chunks"].kind == JArray:
      for ch in j["chunks"]:
        var lines: seq[LogLine] = @[]
        if ch.hasKey("lines") and ch["lines"].kind == JArray:
          for ln in ch["lines"]:
            lines.add(LogLine(
              timestamp: strField(ln, ["ts", "timestamp"]),
              stream: strField(ln, ["stream"], "stdout"),
              pid: optIntField(ln, "pid"),
              text: strField(ln, ["text"]),
            ))
        chunks.add(LogChunk(
          sequence: ch{"sequence"}.getInt(0),
          lines: lines,
        ))
    result = GetLogsResult(
      chunks: chunks,
      nextSequence: j{"nextSequence"}.getInt(afterSequence),
      isFinal: j{"isFinal"}.getBool(false),
    )

proc getRawLogs*(client: ApiClient, token, runId: string,
                 pid = none(int), stream = "", stripAnsi = false): string =
  ## GET /api/v1/ci/runs/{runId}/logs/raw
  withRetry("getRawLogs"):
    let qs = buildQuery([
      ("pid", if pid.isSome: $pid.get() else: ""),
      ("stream", stream),
      ("stripAnsi", if stripAnsi: "true" else: ""),
    ])
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/logs/raw{qs}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token, accept = "text/plain"))
    ensureCISuccess(response, "getRawLogs")
    result = response.body

proc streamLogsSse*(client: ApiClient, token, runId: string,
                    afterSequence = 0, pid = none(int), stream = "",
                    onEvent: proc(eventType, data: string)) =
  ## Streams live SSE events from `GET /api/v1/ci/runs/{runId}/logs` with
  ## `Accept: text/event-stream`. Falls back gracefully on EOF or terminal `complete`.
  let qs = buildQuery([
    ("afterSequence", $afterSequence),
    ("pid", if pid.isSome: $pid.get() else: ""),
    ("stream", stream),
  ])
  let url = client.baseApiUrl & fmt"ci/runs/{runId}/logs{qs}"
  let resp = client.httpClient.request(
    url, httpMethod = HttpGet, headers = ciHeaders(token, accept = "text/event-stream"))
  ensureCISuccess(resp, "streamLogsSse")
  let bodyStream = resp.bodyStream
  if bodyStream == nil:
    return
  var curEvent = "message"
  var dataLines: seq[string] = @[]
  var line = ""
  while bodyStream.readLine(line):
    let trimmed = line.strip(leading = false, chars = {'\r'})
    if trimmed.len == 0:
      if dataLines.len > 0:
        let payload = dataLines.join("\n")
        if onEvent != nil:
          onEvent(curEvent, payload)
        if curEvent == "complete":
          break
      curEvent = "message"
      dataLines.setLen(0)
    elif trimmed.startsWith(":"):
      continue
    elif trimmed.startsWith("event:"):
      curEvent = trimmed[6..^1].strip()
    elif trimmed.startsWith("data:"):
      dataLines.add(trimmed[5..^1].strip())

# ---------------------------------------------------------------------------
# Processes, metrics, and environments
# ---------------------------------------------------------------------------

proc reportProcessEvents*(client: ApiClient, token: string, runId: string,
    starts: seq[ProcessStartEvent],
    exits: seq[ProcessExitEvent],
    metrics: seq[ProcessMetricsEvent],
    environments: seq[ProcessEnvironment],
    limitMs = 0) =
  ## POST /api/v1/ci/runs/{runId}/processes. `limitMs` is `appendLogs`'s.
  withRetryWithin("reportProcessEvents", limitMs.orDefaultLimit, leftMs):
    var jsonStarts = newJArray()
    for s in starts:
      jsonStarts.add(%*{
        "pid": s.pid,
        "parentPid": s.parentPid,
        "binaryPath": s.binaryPath,
        "commandLine": s.commandLine,
        "workingDirectory": s.workingDirectory,
        "environmentId": s.environmentId,
        "startedAt": s.startedAt,
      })

    var jsonExits = newJArray()
    for e in exits:
      jsonExits.add(%*{
        "pid": e.pid,
        "exitCode": e.exitCode,
        "exitedAt": e.exitedAt,
      })

    var jsonMetrics = newJArray()
    for m in metrics:
      jsonMetrics.add(%*{
        "runId": runId,
        "pid": m.pid,
        "timestamp": m.timestamp,
        "cpuPercent": m.cpuPercent,
        "memoryBytes": m.memoryBytes,
        "diskReadBytes": m.diskReadBytes,
        "diskWriteBytes": m.diskWriteBytes,
        "netSendBytes": m.netSendBytes,
        "netRecvBytes": m.netRecvBytes,
      })

    var jsonEnvs = newJArray()
    for env in environments:
      var varsObj = newJObject()
      for kv in env.variables:
        varsObj[kv.key] = newJString(kv.value)
      jsonEnvs.add(%*{
        "id": env.id,
        "variables": varsObj,
      })

    let reqBody = $ %*{
      "starts": jsonStarts,
      "exits": jsonExits,
      "metrics": jsonMetrics,
      "environments": jsonEnvs,
    }
    discard client.boundedAnswer(token, fmt"ci/runs/{runId}/processes", HttpPost,
      reqBody, "reportProcessEvents", leftMs)

proc getProcessTree*(client: ApiClient, token, runId: string): JsonNode =
  ## GET /api/v1/ci/runs/{runId}/processes
  withRetry("getProcessTree"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/processes"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProcessTree")
    result = parseJson(response.body)

proc getProcessDetail*(client: ApiClient, token, runId: string, pid: int): JsonNode =
  ## GET /api/v1/ci/runs/{runId}/processes/{pid}
  withRetry("getProcessDetail"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/processes/{pid}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProcessDetail")
    result = parseJson(response.body)

proc getProcessMetrics*(client: ApiClient, token, runId: string, pid: int): JsonNode =
  ## GET /api/v1/ci/runs/{runId}/processes/{pid}/metrics
  withRetry("getProcessMetrics"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/processes/{pid}/metrics"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProcessMetrics")
    result = parseJson(response.body)

proc getProcessEnvironment*(client: ApiClient, token, runId: string, pid: int): JsonNode =
  ## GET /api/v1/ci/runs/{runId}/processes/{pid}/environment
  withRetry("getProcessEnvironment"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/processes/{pid}/environment"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getProcessEnvironment")
    result = parseJson(response.body)

# ---------------------------------------------------------------------------
# Traces & Downloads
# ---------------------------------------------------------------------------

proc parseIsoTimestamp*(value: string): Option[Time] =
  ## Parses an ISO-8601 timestamp with an explicit UTC offset, as the server
  ## emits for `DateTimeOffset` values: `YYYY-MM-DDTHH:MM:SS`, optional
  ## fractional seconds (any number of digits), then `Z` or `+HH:MM`/`-HH:MM`.
  ## Returns `none` for anything else, including timestamps without an offset.
  let v = value.strip()
  if v.len < 20 or v[10] notin {'T', 't'}:
    return none(Time)
  var i = 19
  var nanos = 0
  if i < v.len and v[i] == '.':
    inc i
    var digits = 0
    while i < v.len and v[i] in Digits:
      if digits < 9:
        nanos = nanos * 10 + (ord(v[i]) - ord('0'))
      inc digits
      inc i
    if digits == 0:
      return none(Time)
    for _ in digits ..< 9:
      nanos = nanos * 10
  var offsetSeconds = 0
  let zone = v[i .. ^1]
  if zone == "Z" or zone == "z":
    discard
  elif zone.len == 6 and zone[0] in {'+', '-'} and zone[3] == ':' and
       zone[1 .. 2].allCharsInSet(Digits) and zone[4 .. 5].allCharsInSet(Digits):
    let mins = parseInt(zone[1 .. 2]) * 60 + parseInt(zone[4 .. 5])
    offsetSeconds = (if zone[0] == '+': mins else: -mins) * 60
  else:
    return none(Time)
  try:
    let base = parse(v[0 ..< 19], "yyyy-MM-dd'T'HH:mm:ss", utc())
    result = some(base.toTime() - initDuration(seconds = offsetSeconds) +
                  initDuration(nanoseconds = nanos))
  except CatchableError:
    result = none(Time)

const
  UploadUrlMinRemainingSeconds* = 5
    ## A presigned upload URL must still be valid for at least this long
    ## according to the local clock. This margin only ever refuses URLs that
    ## are about to expire; the client never extends a URL's validity to
    ## compensate for clock skew.

proc validatePresignedUploadUrl*(uploadUrl: string) =
  ## Accepts `https://` URLs, and `http://` only for loopback hosts
  ## (127.0.0.1, ::1, localhost). Every other scheme is refused.
  let uri = parseUri(uploadUrl)
  let scheme = uri.scheme.toLowerAscii()
  if uri.hostname.len == 0:
    raise newClientSideError("Upload URL has no host; refusing to upload.",
                           "unsupported_upload_url")
  if scheme == "https":
    return
  if scheme == "http" and isLoopbackHost(uri.hostname):
    return
  raise newClientSideError(
    "Refusing to upload to '" & scheme & "://" & uri.hostname &
    "': presigned upload URLs must use https (http only for loopback).",
    "unsupported_upload_url")

proc validateUploadUrlExpiry*(uploadUrlExpiresAt: string, now = getTime()) =
  ## Refuses a missing or unparseable expiry, and one that is in the past or
  ## less than `UploadUrlMinRemainingSeconds` away.
  if uploadUrlExpiresAt.strip().len == 0:
    raise newClientSideError("The server did not provide an upload URL expiry; refusing to upload.",
                           "upload_url_expiry_missing")
  let parsed = parseIsoTimestamp(uploadUrlExpiresAt)
  if parsed.isNone:
    raise newClientSideError("Unparseable upload URL expiry '" & uploadUrlExpiresAt & "'.",
                           "upload_url_expiry_invalid")
  if parsed.get() <= now + initDuration(seconds = UploadUrlMinRemainingSeconds):
    raise newClientSideError("The presigned upload URL has expired (" &
                           uploadUrlExpiresAt & ").", "upload_url_expired")

const
  UploadHeaderContentLength* = "Content-Length"
  UploadHeaderChecksumSha256* = "x-amz-checksum-sha256"

proc headerValue(headers: openArray[(string, string)], name: string): Option[string] =
  for (k, v) in headers:
    if cmpIgnoreCase(k, name) == 0:
      return some(v)
  none(string)

const UploadBlockBytes = 256 * 1024
  ## A file is read and sent in blocks of this size.

type UploadFile* = object
  ## An open file to upload, with the size and the SHA-256 it had when
  ## `openUploadFile` read it.
  file: File
  sizeBytes*: int64
  checksum: MDigest[256]

proc close*(upload: UploadFile) =
  upload.file.close()

proc openUploadFile*(path: string): UploadFile =
  ## Reads the file at `path` once, a block at a time. The caller closes it.
  result.file = open(path, fmRead)
  try:
    var context: sha256
    context.init()
    var data = newString(UploadBlockBytes)
    while true:
      let count = result.file.readBuffer(addr data[0], data.len)
      if count == 0:
        break
      context.update(data.toOpenArray(0, count - 1))
      result.sizeBytes += count.int64
    result.checksum = context.finish()
  except CatchableError as e:
    result.close()
    raise e

proc validateUploadHeaders*(headers: openArray[(string, string)],
                            upload: UploadFile) =
  ## The presigned PUT is signed for exactly `Content-Length` and
  ## `x-amz-checksum-sha256` (the base64 of the body's SHA-256). Both must be
  ## present, each once, and match `upload`; no other header is accepted.
  ## Names are compared case-insensitively.
  var seenLength, seenChecksum = 0
  for (k, _) in headers:
    if cmpIgnoreCase(k, UploadHeaderContentLength) == 0: inc seenLength
    elif cmpIgnoreCase(k, UploadHeaderChecksumSha256) == 0: inc seenChecksum
    else:
      raise newClientSideError("The server named an unexpected upload header '" & k &
                               "'; refusing to upload.", "upload_headers_invalid")
  if seenLength != 1 or seenChecksum != 1:
    raise newClientSideError("The server did not provide the signed upload headers (" &
                             UploadHeaderContentLength & ", " & UploadHeaderChecksumSha256 &
                             "); refusing to upload.", "upload_headers_missing")
  let wantLength = $upload.sizeBytes
  let wantChecksum = base64.encode(upload.checksum.data)
  if headerValue(headers, UploadHeaderContentLength).get().strip() != wantLength:
    raise newClientSideError("The signed upload length does not match the trace (" &
                             wantLength & " bytes); refusing to upload.",
                             "upload_headers_mismatch")
  if headerValue(headers, UploadHeaderChecksumSha256).get().strip() != wantChecksum:
    raise newClientSideError("The signed upload checksum does not match the trace's SHA-256; " &
                             "refusing to upload.", "upload_headers_mismatch")

proc uploadDeadlineMs*(sizeBytes: int): int =
  ## How long an upload may take: 120 s, and 1 s for every 256 KiB.
  120_000 + sizeBytes * 1000 div (256 * 1024)

proc within[T](step: Future[T], until: MonoTime, limitMs: int): T =
  ## Waits for one step of an upload, but not past `until`, the end of the
  ## whole upload's `limitMs`. A step that is too late is not waited for again.
  let leftMs = (until - getMonoTime()).inMilliseconds.int
  if not waitFor(step.withTimeout(max(leftMs, 0))):
    raise newClientSideError("The trace upload did not finish within " &
                             $(limitMs div 1000) & " s.", "upload_timed_out")
  waitFor step

proc putPresignedUpload*(uploadUrl, uploadUrlExpiresAt: string,
                         uploadHeaders: openArray[(string, string)], upload: UploadFile,
                         now = getTime(), deadlineMs = 0, caFile = "") =
  ## Uploads `upload` with a single HTTP PUT to a presigned storage URL, after
  ## `validatePresignedUploadUrl`, `validateUploadUrlExpiry` and
  ## `validateUploadHeaders` pass; otherwise nothing is sent. The request
  ## carries exactly the signed `uploadHeaders`. The URL itself carries the
  ## authorization, so the request uses a connection of its own: no Authorization
  ## header, cookie or other CI credential is sent, and redirects are not
  ## followed. For https the storage server's certificate must name the URL's
  ## host, checked during the handshake, before any of the upload is sent. A
  ## non-2xx response, or a host whose name cannot be checked, raises
  ## `CIApiError`, and so does an upload that is not answered within
  ## `deadlineMs` (0: `uploadDeadlineMs`); it is then given up. A name lookup
  ## counts, but is only ended by the system's own limit. No message names the
  ## URL's path or query. `caFile` replaces the system's CA certificates; a
  ## thread reads it once for each host.
  validatePresignedUploadUrl(uploadUrl)
  validateUploadUrlExpiry(uploadUrlExpiresAt, now)
  validateUploadHeaders(uploadHeaders, upload)
  if uploadUrl.contains({'\0'..' ', '\x7f'}):
    raise newClientSideError("The upload URL contains a space or a control character; " &
                             "refusing to upload.", "unsupported_upload_url")
  let limitMs = if deadlineMs > 0: deadlineMs else: uploadDeadlineMs(upload.sizeBytes.int)
  let until = getMonoTime() + initDuration(milliseconds = limitMs)
  let url = parseUri(uploadUrl)
  let host = if ':' in url.hostname: "[" & url.hostname & "]" else: url.hostname
  var head = "PUT " & (if url.path.startsWith("/"): "" else: "/") & url.path &
    (if url.query.len > 0: "?" & url.query else: "") & " HTTP/1.1\r\nHost: " & host &
    (if url.port.len > 0: ":" & url.port else: "") & "\r\nConnection: close\r\n"
  for (k, v) in uploadHeaders:
    head.add(k & ": " & v.strip() & "\r\n")
  var status = ""
  try:
    let context = contextForUrl(uploadUrl, caFile)  # nil for http
    let port = if url.port.len > 0: parseInt(url.port) elif context.isNil: 80 else: 443
    let socket = asyncnet.dial(url.hostname, Port(port)).within(until, limitMs)
    defer:
      try: socket.close()
      except CatchableError: discard  # the upload's own result is what counts
    if not context.isNil:
      context.wrapConnectedSocket(socket, handshakeAsClient, url.hostname)
    socket.send(head & "\r\n").within(until, limitMs)
    upload.file.setFilePos(0)
    var data = newString(UploadBlockBytes)
    var leftBytes = upload.sizeBytes
    while leftBytes > 0:
      let count = upload.file.readBuffer(addr data[0], min(leftBytes, data.len.int64).int)
      if count == 0:
        raise newClientSideError("The file became shorter while it was uploaded.",
                                 "upload_failed")
      socket.send(data[0 ..< count]).within(until, limitMs)
      leftBytes -= count.int64
    status = socket.recvLine().within(until, limitMs)
  except CIApiError:
    raise
  except PeerNameError as e:
    raise newClientSideError("Refusing to upload: " & e.msg, "upload_refused")
  except CatchableError as e:
    # The first line only: a debug build appends the stack trace.
    raise newClientSideError("Presigned trace upload failed: " &
                             e.msg.split('\n')[0], "upload_failed")
  # "HTTP/1.1 200 OK"
  let code = if status.len >= 12 and status.startsWith("HTTP/1.") and
                status[9 .. 11].allCharsInSet(Digits): parseInt(status[9 .. 11]) else: 0
  if code < 200 or code >= 300:
    let err = newException(CIApiError, "Presigned trace upload failed: " &
      (if code > 0: "HTTP " & $code else: "no HTTP answer"))
    err.statusCode = code
    err.errorCode = "upload_failed"
    raise err

proc parseUploadHeaders(j: JsonNode): seq[(string, string)] =
  let h = j{"uploadHeaders"}
  if h.isNil or h.kind != JObject:
    return @[]
  for k, v in h:
    if v.kind != JString:
      raise newClientSideError("Upload header '" & k & "' is not a string; refusing to upload.",
                               "upload_headers_invalid")
    result.add((k, v.getStr()))

proc uploadTraceMetadata*(client: ApiClient, token: string, runId: string,
                          recordingId: string,
                          fileName: string, sizeBytes: int64,
                          contentHash: string,
                          pid: int = 0,
                          limitMs = 0): CITraceUploadRegistration =
  ## POST /api/v1/ci/runs/{runId}/traces
  ##
  ## Registers a trace. The server assigns the storage key, so none is sent;
  ## the response carries a presigned `uploadUrl` (with its
  ## `uploadUrlExpiresAt` and the `uploadHeaders` it is signed with) to which
  ## the bytes are then PUT. Raises `CIApiError` when there is no answer
  ## within `limitMs` (0: `AnswerLimitMs`).
  withRetryWithin("uploadTraceMetadata", limitMs.orDefaultLimit, leftMs):
    var payload = %*{
      "recordingId": recordingId,
      "fileName": fileName,
      "sizeBytes": sizeBytes,
      "contentHash": contentHash,
    }
    if pid > 0:
      payload["pid"] = %pid
    let j = parseJson(client.boundedAnswer(token, fmt"ci/runs/{runId}/traces",
      HttpPost, $payload, "uploadTraceMetadata", leftMs))
    result = CITraceUploadRegistration(
      traceId: strField(j, ["id", "recordingId"]),
      uploadUrl: strField(j, ["uploadUrl"]),
      uploadUrlExpiresAt: strField(j, ["uploadUrlExpiresAt"]),
      uploadHeaders: parseUploadHeaders(j),
    )

proc confirmTraceUpload*(client: ApiClient, token, runId, traceId: string,
                         limitMs = 0) =
  ## POST /api/v1/ci/runs/{runId}/traces/{traceId}/confirm
  ##
  ## Asks the server to check the stored object's size and SHA-256 against
  ## the registration; only a confirmed trace is downloadable. Idempotent.
  ## `limitMs` is `uploadTraceMetadata`'s.
  withRetryWithin("confirmTraceUpload", limitMs.orDefaultLimit, leftMs):
    discard client.boundedAnswer(token,
      fmt"ci/runs/{runId}/traces/{traceId}/confirm", HttpPost, "",
      "confirmTraceUpload", leftMs)

proc uploadTrace*(client: ApiClient, token, runId, recordingId, fileName,
                  path: string, pid: int = 0, deadlineMs = 0,
                  answerLimitMs = 0): CITraceUploadRegistration =
  ## Registers the trace in the file at `path` (with its SHA-256 content hash
  ## and size), uploads the file to the presigned URL the server returns with
  ## exactly the signed headers it names, and then confirms the upload. The
  ## file is read in blocks and never held in memory as a whole.
  ## `deadlineMs` is `putPresignedUpload`'s; `answerLimitMs` limits the
  ## registration and the confirmation, each (0: `AnswerLimitMs`).
  let upload = openUploadFile(path)
  defer: upload.close()
  let contentHash = "sha256:" & toLowerAscii($upload.checksum)
  result = uploadTraceMetadata(client, token, runId, recordingId, fileName,
                               upload.sizeBytes, contentHash, pid, answerLimitMs)
  if result.traceId != result.traceId.strip() or not isUuidLike(result.traceId):
    raise newClientSideError("The server returned an invalid trace id '" &
                             result.traceId & "'; refusing to upload.", "invalid_trace_id")
  putPresignedUpload(result.uploadUrl, result.uploadUrlExpiresAt,
                     result.uploadHeaders, upload, deadlineMs = deadlineMs)
  confirmTraceUpload(client, token, runId, result.traceId, answerLimitMs)

proc listTraces*(client: ApiClient, token, runId: string): seq[CIRunTraceInfo] =
  ## GET /api/v1/ci/runs/{runId}/traces
  withRetry("listTraces"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/traces"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "listTraces")
    let j = parseJson(response.body)
    result = @[]
    if j.kind == JArray:
      for t in j:
        result.add(CIRunTraceInfo(
          id: strField(t, ["id", "traceId"]),
          runId: strField(t, ["runId"]),
          tenantId: strField(t, ["tenantId"]),
          pid: optIntField(t, "pid"),
          fileName: strField(t, ["fileName"]),
          sizeBytes: t{"sizeBytes"}.getBiggestInt(0).int64,
          s3Key: strField(t, ["s3Key"]),
          contentHash: strField(t, ["contentHash"]),
          uploadedAt: strField(t, ["uploadedAt"]),
        ))

proc getTraceDownloadUrl*(client: ApiClient, token, runId, traceId: string): CITraceDownloadInfo =
  ## GET /api/v1/ci/runs/{runId}/traces/{traceId}/download-url
  withRetry("getTraceDownloadUrl"):
    let url = client.baseApiUrl & fmt"ci/runs/{runId}/traces/{traceId}/download-url"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "getTraceDownloadUrl")
    let j = parseJson(response.body)
    result = CITraceDownloadInfo(
      traceId: strField(j, ["traceId", "id"], traceId),
      runId: strField(j, ["runId"], runId),
      fileName: strField(j, ["fileName"]),
      sizeBytes: j{"sizeBytes"}.getBiggestInt(0).int64,
      contentHash: strField(j, ["contentHash"]),
      downloadUrl: strField(j, ["downloadUrl"]),
      expiresAt: strField(j, ["expiresAt"]),
    )

proc validateDownloadUrl*(downloadUrl: string) =
  ## The same rule as `validatePresignedUploadUrl`: `https://`, and `http://`
  ## only for loopback hosts (127.0.0.1, ::1, localhost).
  let uri = parseUri(downloadUrl)
  let scheme = uri.scheme.toLowerAscii()
  if uri.hostname.len > 0 and
     (scheme == "https" or (scheme == "http" and isLoopbackHost(uri.hostname))):
    return
  raise newClientSideError(
    "Refusing to download from '" & scheme & "://" & uri.hostname &
    "': download URLs must use https (http only for loopback).",
    "unsupported_download_scheme")

proc expectedSha256Hex(expectedHash: string): string =
  ## A trace's declared content hash as 64 lower-case hex digits: SHA-256,
  ## optionally prefixed with `sha256:` (case-insensitive). A missing hash or
  ## one in any other format is refused.
  var expected = expectedHash.strip().toLowerAscii()
  if expected.len == 0:
    raise newClientSideError(
      "The server did not provide a content hash for this trace; refusing to save it unverified.",
      "content_hash_missing")
  if expected.startsWith("sha256:"):
    expected = expected["sha256:".len .. ^1]
  if expected.len != 64 or not expected.allCharsInSet(HexDigits):
    raise newClientSideError(
      "Unsupported content hash format '" & expectedHash & "'; expected a SHA-256 hex digest.",
      "content_hash_unsupported")
  expected

proc verifyContentDigest(actual, expectedHash: string) =
  let expected = expectedSha256Hex(expectedHash)
  if actual.toLowerAscii() != expected:
    raise newClientSideError(
      "Downloaded trace does not match its content hash (expected sha256:" &
      expected & ", got sha256:" & actual.toLowerAscii() & "); nothing was saved.",
      "content_hash_mismatch")

proc verifyContentHash*(bytes, expectedHash: string) =
  ## Checks `bytes` against a trace's declared content hash: SHA-256, as
  ## 64 hex digits, optionally prefixed with `sha256:` (case-insensitive).
  ## A missing hash or one in any other format is refused, as is a mismatch.
  verifyContentDigest($sha256.digest(bytes), expectedHash)

const
  DownloadRefusalCodes: array[DownloadRefusal, string] = [
    drUrl: "unsupported_download_scheme",
    drRedirect: "download_redirect_refused",
    drStatus: "download_failed",
    drTooLarge: "download_too_large",
    drTruncated: "download_truncated",
    drProtocol: "download_failed",
    drTimeout: "download_timed_out",
  ]

proc downloadFromUrl*(client: ApiClient, downloadUrl, outputPath,
                      expectedHash: string, force = false,
                      declaredSize = 0'i64,
                      maxBytes = DefaultMaxDownloadBytes) =
  ## Downloads `downloadUrl` (see `validateDownloadUrl`) to `outputPath`.
  ##
  ## The body is streamed into a temporary file next to `outputPath` (see
  ## `ci_safe_file.beginSafeWrite`) while its SHA-256 is computed, and is
  ## never held in memory as a whole. It may be at most `declaredSize` bytes
  ## (the size the server gave for the trace) when that is positive, and never
  ## more than `maxBytes`; past the limit the download stops
  ## (`download_too_large`). The request goes through a client of its own that
  ## sends no CI credential and follows no redirect: `validateDownloadUrl`
  ## judges the URL the server named, and a redirect would fetch from a URL
  ## nobody checked, so a 3xx answer is refused (`download_redirect_refused`).
  ##
  ## Only when the bytes match `expectedHash` is the file moved into place.
  ## The output is never overwritten unless `force` is set, and a symlink at
  ## `outputPath` is never followed. On any refusal no file is left. The
  ## parent directory of `outputPath` must already exist.
  discard client
  validateDownloadUrl(downloadUrl)
  discard expectedSha256Hex(expectedHash)
  let limit =
    if declaredSize > 0: min(declaredSize, maxBytes) else: maxBytes
  var writer: SafeFileWriter
  try:
    writer = beginSafeWrite(outputPath)
  except SafeFileError as e:
    raise newClientSideError(e.msg, "output_write_failed")
  try:
    var ctx: sha256
    ctx.init()
    discard streamDownload(downloadUrl, limit, proc (chunk: string) =
      ctx.update(chunk)
      writeSafe(writer, chunk))
    let actual = $ctx.finish()
    ctx.clear()
    verifyContentDigest(actual, expectedHash)
    commitSafeWrite(writer, replace = force)
  except DownloadRefused as e:
    let err = newClientSideError(e.msg, DownloadRefusalCodes[e.refusal])
    err.statusCode = e.status
    raise err
  except SafeFileError as e:
    if e.alreadyExists:
      raise newClientSideError(
        outputPath & " already exists; pass --force to replace it.",
        "output_exists")
    raise newClientSideError(e.msg, "output_write_failed")
  except CIApiError:
    raise
  except CatchableError as e:
    raise newClientSideError("The download failed: " & e.msg, "download_failed")
  finally:
    abortSafeWrite(writer)

# ---------------------------------------------------------------------------
# CI API Tokens
# ---------------------------------------------------------------------------

proc listTokens*(client: ApiClient, token, tenantId: string,
                 projectId = "", projectSlug = ""): seq[CIApiTokenMeta] =
  ## GET /api/v1/tenants/{tenantId}/ci/tokens
  withRetry("listTokens"):
    let qs = buildQuery([
      ("projectId", projectId),
      ("projectSlug", projectSlug),
    ])
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/ci/tokens{qs}"
    let response = client.httpClient.request(
      url, httpMethod = HttpGet, headers = ciHeaders(token))
    ensureCISuccess(response, "listTokens")
    let j = parseJson(response.body)
    result = @[]
    let arr = if j.hasKey("tokens") and j["tokens"].kind == JArray: j["tokens"] else: newJArray()
    for t in arr:
      var scopes: seq[string] = @[]
      if t.hasKey("scopes") and t["scopes"].kind == JArray:
        for s in t["scopes"]:
          if s.kind == JString:
            scopes.add(s.getStr())
      result.add(CIApiTokenMeta(
        tokenId: strField(t, ["tokenId", "id"]),
        name: strField(t, ["name"]),
        projectId: strField(t, ["projectId"]),
        scopes: scopes,
        createdAt: strField(t, ["createdAt"]),
        lastUsedAt: strField(t, ["lastUsedAt"]),
        revokedAt: strField(t, ["revokedAt"]),
      ))

proc createToken*(client: ApiClient, token, tenantId, name: string,
                  scopes: seq[string],
                  projectId = "", projectSlug = ""): CICreatedToken =
  ## POST /api/v1/tenants/{tenantId}/ci/tokens
  withRetry("createToken"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/ci/tokens"
    var payload = %*{
      "name": name,
      "scopes": scopes,
    }
    if projectId.len > 0:
      payload["projectId"] = %projectId
    elif projectSlug.len > 0:
      payload["projectSlug"] = %projectSlug
    let response = client.httpClient.request(
      url, httpMethod = HttpPost, headers = ciHeaders(token), body = $payload)
    ensureCISuccess(response, "createToken")
    let j = parseJson(response.body)
    result = CICreatedToken(
      tokenId: strField(j, ["tokenId", "id"]),
      rawToken: strField(j, ["rawToken"]),
      projectId: strField(j, ["projectId"]),
    )

proc revokeToken*(client: ApiClient, token, tenantId, tokenId: string) =
  ## DELETE /api/v1/tenants/{tenantId}/ci/tokens/{tokenId}
  withRetry("revokeToken"):
    let url = client.baseApiUrl & fmt"tenants/{tenantId}/ci/tokens/{tokenId}"
    let response = client.httpClient.request(
      url, httpMethod = HttpDelete, headers = ciHeaders(token))
    ensureCISuccess(response, "revokeToken")
