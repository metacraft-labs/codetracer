## src/tests/cli/ct_ci_parity_test.nim
##
## End-to-end integration tests for `mcl login` credential resolution and
## `ct ci` CLI parity (`CIP-AREQ1`) against a real local loopback HTTP server
## implementing the CodeTracer CI `/api/v1` contract.
##
## Justification for test HTTP fixture server: this unit/CLI lane runs without
## external network or Postgres/S3 services, so a real loopback TCP/HTTP server
## (std/asynchttpserver in a background thread) exercises the real HTTP client,
## Bearer auth header, query-parameter encoding, JSON parsing, SSE streaming,
## file download, and 401/403 exit-code semantics over real sockets.

import std/[asynchttpserver, asyncdispatch, atomics, httpclient, json, options, os,
            strutils, tables, unittest]

import ../../ct/online_sharing/api_client
import ./fixture_server_stop
import ../../ct/ci/[mcl_credentials, ci_api_client, ci_commands]

const
  ValidMclJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEiLCJlbWFpbCI6ImRldkBhY21lLnRlc3QifQ.sig"
  TenantId = "99999999-0000-0000-0000-000000000001"
  ProjectId = "11111111-1111-1111-1111-111111111111"
  RunId = "aaaa0002-0000-0000-0000-000000000046"
  RetryRunId = "aaaa0009-0000-0000-0000-000000000048"
  TraceId = "bbbb0001-0000-0000-0000-000000000001"
  TokenId = "cccc0001-0000-0000-0000-000000000001"

var
  gServerPort: Atomic[int]
  gStopServer: Atomic[bool]

proc runFixtureServer(tracePath: string) {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc cb(req: Request) {.async.} =
      let path = req.url.path
      if path == "/_shutdown":
        await req.respond(Http200, "ok", newHttpHeaders({"Connection": "close"}))
        gStopServer.store(true)
        return
      if req.reqMethod == HttpGet and path == "/_trace-blob":
        # Stands in for the presigned storage URL: served without auth.
        await req.respond(Http200, readFile(tracePath))
        return
      let auth = req.headers.getOrDefault("authorization")
      if auth != "Bearer " & ValidMclJwt:
        await req.respond(Http401, $ %*{"code": "unauthorized", "detail": "Valid mcl login token required."},
                          newHttpHeaders({"Content-Type": "application/json"}))
        return
      let query = req.url.query
      let accept = req.headers.getOrDefault("accept")
      let jsonHdrs = newHttpHeaders({"Content-Type": "application/json"})

      if req.reqMethod == HttpGet and path == "/api/v1/me":
        await req.respond(Http200, $ %*{
          "userId": "user-1",
          "email": "dev@acme.test",
          "displayName": "dev@acme.test",
          "authScheme": "MclBearer",
          "tenants": [{"tenantId": TenantId, "slug": "acme", "displayName": "Acme", "role": "Owner"}],
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants":
        await req.respond(Http200, $ %*{
          "tenants": [{"tenantId": TenantId, "slug": "acme", "displayName": "Acme", "role": "Owner"}],
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/projects":
        await req.respond(Http200, $ %*{
          "items": [{
            "id": ProjectId,
            "slug": "acme-codetracer",
            "displayName": "acme/codetracer",
            "repositoryUrl": "https://github.com/acme/codetracer",
            "defaultBranch": "agents",
            "isRegistered": true,
            "runCount": 2,
          }],
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/projects/acme-codetracer":
        await req.respond(Http200, $ %*{
          "id": ProjectId,
          "slug": "acme-codetracer",
          "displayName": "acme/codetracer",
          "repositoryUrl": "https://github.com/acme/codetracer",
          "defaultBranch": "agents",
          "isRegistered": true,
          "runCount": 2,
        }, jsonHdrs)
      elif req.reqMethod == HttpPost and path == "/api/v1/tenants/" & TenantId & "/projects":
        await req.respond(Http201, $ %*{
          "project": {
            "id": ProjectId,
            "slug": "acme-new",
            "displayName": "acme/new",
            "repositoryUrl": "https://github.com/acme/new",
            "defaultBranch": "main",
            "isRegistered": true,
            "runCount": 0,
          },
          "initialToken": {
            "tokenId": TokenId,
            "rawToken": "ct_ci_newtoken",
            "projectId": ProjectId,
          },
        }, jsonHdrs)
      elif req.reqMethod == HttpPatch and path == "/api/v1/tenants/" & TenantId & "/projects/acme-codetracer":
        await req.respond(Http200, $ %*{
          "id": ProjectId,
          "slug": "acme-codetracer",
          "displayName": "CodeTracer Updated",
          "repositoryUrl": "https://github.com/acme/codetracer",
          "defaultBranch": "dev",
          "isRegistered": true,
          "runCount": 2,
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/projects/acme-codetracer/insights":
        await req.respond(Http200, $ %*{
          "slug": "acme-codetracer",
          "displayName": "acme/codetracer",
          "summary": {"totalRuns": 2, "passedRuns": 1, "failedRuns": 1, "canceledRuns": 0, "successRatePercent": 50.0},
          "recentRuns": [{"sequenceNumber": 46, "status": "Failed"}],
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/insights":
        await req.respond(Http200, $ %*{
          "overall": {"totalRuns": 2, "passedRuns": 1, "failedRuns": 1, "canceledRuns": 0},
          "projects": [],
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/ci/runs":
        await req.respond(Http200, $ %*{
          "items": [{
            "runId": RunId,
            "tenantId": TenantId,
            "projectId": ProjectId,
            "sequenceNumber": 46,
            "status": "Failed",
            "repositoryUrl": "https://github.com/acme/codetracer",
            "headCommitSha": "def4567890",
            "branchName": "main",
            "label": "CI / concurrent-writes",
            "processMonitoring": true,
            "queuedAt": "2026-12-17T09:50:00Z",
            "durationSeconds": 221,
            "exitCode": 1,
          }],
          "totalCount": 1,
          "page": 1,
          "pageSize": 50,
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId:
        await req.respond(Http200, $ %*{
          "runId": RunId,
          "tenantId": TenantId,
          "projectId": ProjectId,
          "sequenceNumber": 46,
          "status": "Failed",
          "repositoryUrl": "https://github.com/acme/codetracer",
          "headCommitSha": "def4567890",
          "branchName": "main",
          "label": "CI / concurrent-writes",
          "processMonitoring": true,
          "queuedAt": "2026-12-17T09:50:00Z",
          "durationSeconds": 221,
          "exitCode": 1,
        }, jsonHdrs)
      elif req.reqMethod == HttpPost and path == "/api/v1/ci/runs/" & RunId & "/retry":
        await req.respond(Http201, $ %*{
          "runId": RetryRunId,
          "tenantId": TenantId,
          "projectId": ProjectId,
          "sequenceNumber": 48,
          "status": "Queued",
          "repositoryUrl": "https://github.com/acme/codetracer",
          "headCommitSha": "def4567890",
          "branchName": "main",
          "label": "CI / concurrent-writes",
          "processMonitoring": true,
          "queuedAt": "2026-12-17T10:20:00Z",
        }, jsonHdrs)
      elif req.reqMethod == HttpPost and path == "/api/v1/ci/runs/" & RunId & "/cancel":
        await req.respond(Http204, "")
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/logs":
        if "text/event-stream" in accept:
          let sse = "event: log\ndata: {\"sequence\":1,\"lines\":[{\"ts\":\"2026-12-17T09:50:02Z\",\"stream\":\"stdout\",\"pid\":1239,\"text\":\"live line 1\"}]}\n\nevent: complete\ndata: {\"status\":\"Failed\"}\n\n"
          await req.respond(Http200, sse, newHttpHeaders({"Content-Type": "text/event-stream"}))
        else:
          let pidFiltered = "pid=1239" in query
          var lines = newJArray()
          if not pidFiltered:
            lines.add(%*{"ts": "2026-12-17T09:50:01Z", "stream": "stdout", "pid": 1235, "text": "cc main.c"})
          lines.add(%*{"ts": "2026-12-17T09:50:02Z", "stream": "stderr", "pid": 1239, "text": "FAIL test_concurrent_writes"})
          await req.respond(Http200, $ %*{
            "chunks": [{"sequence": 1, "lines": lines}],
            "nextSequence": 1,
            "isFinal": true,
          }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/logs/raw":
        await req.respond(Http200, "cc main.c\nFAIL test_concurrent_writes\n",
                          newHttpHeaders({"Content-Type": "text/plain"}))
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/processes":
        await req.respond(Http200, $ %*{
          "roots": [{
            "process": {"pid": 1239, "parentPid": 1234, "binaryPath": "/bin/test_cw", "commandLine": "./test_cw", "exitCode": 1},
            "children": [],
          }],
          "totalProcesses": 1,
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/processes/1239":
        await req.respond(Http200, $ %*{
          "process": {"pid": 1239, "parentPid": 1234, "binaryPath": "/bin/test_cw", "commandLine": "./test_cw", "exitCode": 1},
          "metricsCount": 1,
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/processes/1239/metrics":
        await req.respond(Http200, $ %*[{
          "runId": RunId, "pid": 1239, "timestamp": "2026-12-17T09:50:02Z",
          "cpuPercent": 42.5, "memoryBytes": 16777216,
        }], jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/processes/1239/environment":
        await req.respond(Http200, $ %*{
          "environmentId": "env-sha256",
          "variables": {"CI": "true", "SEED": "42"},
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/traces":
        await req.respond(Http200, $ %*[{
          "id": TraceId, "runId": RunId, "tenantId": TenantId, "pid": 1239,
          "fileName": "test_concurrent_writes.trace", "sizeBytes": 17,
          "s3Key": "ci/test.trace", "contentHash": "sha256:abc",
          "uploadedAt": "2026-12-17T09:53:40Z",
        }], jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId & "/traces/" & TraceId & "/download-url":
        await req.respond(Http200, $ %*{
          "traceId": TraceId, "runId": RunId,
          "fileName": "test_concurrent_writes.trace", "sizeBytes": 17,
          # sha256("TRACE_BYTES_12345")
          "contentHash": "sha256:bc2f56c53b285a3318da2dd5d453179f27285321860b52b8cccc708d71abe4f9",
          "downloadUrl": "http://127.0.0.1:" & $gServerPort.load() & "/_trace-blob",
          "expiresAt": "2026-12-17T11:00:00Z",
        }, jsonHdrs)
      elif req.reqMethod == HttpGet and path == "/api/v1/tenants/" & TenantId & "/ci/tokens":
        await req.respond(Http200, $ %*{
          "tokens": [{"tokenId": TokenId, "name": "ci-bot", "projectId": ProjectId, "scopes": ["ci:write", "traces:upload"], "createdAt": "2026-12-17T08:00:00Z"}],
        }, jsonHdrs)
      elif req.reqMethod == HttpPost and path == "/api/v1/tenants/" & TenantId & "/ci/tokens":
        await req.respond(Http200, $ %*{"tokenId": TokenId, "rawToken": "ct_ci_secret", "projectId": ProjectId}, jsonHdrs)
      elif req.reqMethod == HttpDelete and path == "/api/v1/tenants/" & TenantId & "/ci/tokens/" & TokenId:
        await req.respond(Http204, "")
      else:
        await req.respond(Http404, $ %*{"code": "not_found", "path": path}, jsonHdrs)

    server.listen(Port(0), "127.0.0.1")
    gServerPort.store(int(server.getPort()))
    var acceptFut = server.acceptRequest(cb)
    while not gStopServer.load():
      poll(20)
      if acceptFut.finished:
        acceptFut = server.acceptRequest(cb)
    server.close()

suite "mcl login credential loader & ct ci parity (CIP-AREQ1)":
  test "mcl_credentials reads profile config.toml, MCL_TOKEN, MCL_TOKEN_FILE, plaintext fixture, and rejects expired/missing sessions":
    let tmpDir = getTempDir() / "ct_ci_mcl_test_" & $getCurrentProcessId()
    createDir(tmpDir / "mcl")
    defer: removeDir(tmpDir)

    writeFile(tmpDir / "mcl" / "config.toml", """
default_profile = "work"

[profile.work]
api = "https://ci.example.test"
org = "acme"
subject = "dev@acme.test"
""")

    # 1. Negative control: unauthenticated with store=none yields structured unauthenticated state.
    var env = initTable[string, string]()
    env["XDG_CONFIG_HOME"] = tmpDir
    env["MCL_CREDENTIAL_STORE"] = "none"
    let unauth = resolveMclAuth(env, allowRunnerToken = false)
    check not unauth.authenticated
    check unauth.profile == "work"
    check unauth.org == "acme"
    check unauth.baseUrl == "https://ci.example.test"
    check "mcl auth login" in unauth.remedy

    # 2. Plaintext fixture store (matching metacraft-cli's schema & profile key).
    writeFile(tmpDir / "mcl" / "credentials.json", $ %*{
      "work": $ %*{
        "endpoint": "https://api.fixture.test",
        "access_token": ValidMclJwt,
        "expires_at": 4102444800,
        "subject": "dev@acme.test",
      }
    })
    env["MCL_CREDENTIAL_STORE"] = "plaintext-file"
    let fromStore = resolveMclAuth(env, allowRunnerToken = false, nowUnix = 1700000000)
    check fromStore.authenticated
    check fromStore.token == ValidMclJwt
    check fromStore.source == masMclPlaintextFixture
    check fromStore.baseUrl == "https://api.fixture.test"

    # 3. Expired session is rejected cleanly.
    let expiredRes = resolveMclAuth(env, allowRunnerToken = false, nowUnix = 4102444801)
    check not expiredRes.authenticated
    check expiredRes.expired

    # 4. MCL_TOKEN_FILE takes precedence over keyring.
    let tokFile = tmpDir / "broker_token.json"
    writeFile(tokFile, $ %*{"access_token": "jwt-from-file", "expires_at": 4102444800})
    env["MCL_TOKEN_FILE"] = tokFile
    let fromFile = resolveMclAuth(env, allowRunnerToken = false, nowUnix = 1700000000)
    check fromFile.authenticated
    check fromFile.token == "jwt-from-file"
    check fromFile.source == masMclTokenFile

    # 5. MCL_TOKEN takes precedence over MCL_TOKEN_FILE.
    env["MCL_TOKEN"] = "jwt-from-env"
    let fromEnv = resolveMclAuth(env, allowRunnerToken = false)
    check fromEnv.authenticated
    check fromEnv.token == "jwt-from-env"
    check fromEnv.source == masMclEnv

  test "all ct ci parity subcommands succeed against HTTP API with mcl login token and reject bad tokens with exit 3":
    let tmpDir = getTempDir() / "ct_ci_http_test_" & $getCurrentProcessId()
    createDir(tmpDir)
    defer: removeDir(tmpDir)
    let traceFile = tmpDir / "fixture.trace"
    writeFile(traceFile, "TRACE_BYTES_12345")
    gStopServer.store(false)
    gServerPort.store(0)

    var thr: Thread[string]
    createThread(thr, runFixtureServer, traceFile)
    for _ in 0 .. 100:
      if gServerPort.load() > 0: break
      sleep(20)
    check gServerPort.load() > 0

    let baseUrl = "http://127.0.0.1:" & $gServerPort.load()
    let goodAuth = MclAuthResolution(
      authenticated: true,
      token: ValidMclJwt,
      source: masMclEnv,
      profile: "default",
      baseUrl: baseUrl,
      org: "acme",
    )
    let badAuth = MclAuthResolution(
      authenticated: true,
      token: "invalid-token",
      source: masMclEnv,
      profile: "default",
      baseUrl: baseUrl,
      org: "acme",
    )

    # Negative control: broken token returns exit code 3 (ExitAuthRequired) cleanly without crashing.
    check ciWhoamiCommand(badAuth, asJson = true) == ExitAuthRequired
    check ciListRunsCommand(badAuth, none(string), none(string), none(string), none(string), none(string), 1, 10, asJson = true) == ExitAuthRequired

    # Positive controls across every parity subcommand:
    check ciWhoamiCommand(goodAuth, asJson = true) == 0
    check ciOrgsCommand(goodAuth, asJson = true) == 0
    check ciProjectsCommand(goodAuth, "list", none(string), none(string), none(string), none(string), false, asJson = true) == 0
    check ciProjectsCommand(goodAuth, "show", some("acme-codetracer"), none(string), none(string), none(string), false, asJson = true) == 0
    check ciProjectsCommand(goodAuth, "create", none(string), some("https://github.com/acme/new"), some("acme/new"), some("main"), true, asJson = true) == 0
    check ciProjectsCommand(goodAuth, "update", some("acme-codetracer"), none(string), some("CodeTracer Updated"), some("dev"), false, asJson = true) == 0
    check ciProjectsCommand(goodAuth, "insights", some("acme-codetracer"), none(string), none(string), none(string), false, asJson = true) == 0
    check ciListRunsCommand(goodAuth, some("Failed"), some("main"), none(string), some("acme-codetracer"), some("concurrent"), 1, 20, asJson = true) == 0
    check ciStatusCommand(goodAuth, some(RunId), asJson = true) == 0
    check ciLogsCommand(goodAuth, some(RunId), some(1239), some("stderr"), 0, 100, false, false, false, asJson = true) == 0
    check ciLogsCommand(goodAuth, some(RunId), none(int), none(string), 0, 100, false, true, true, asJson = false) == 0
    check ciLogsCommand(goodAuth, some(RunId), none(int), none(string), 0, 100, true, false, false, asJson = true) == 0
    check ciProcessesCommand(goodAuth, some(RunId), none(int), false, false, asJson = true) == 0
    check ciProcessesCommand(goodAuth, some(RunId), some(1239), false, false, asJson = true) == 0
    check ciProcessesCommand(goodAuth, some(RunId), some(1239), true, false, asJson = true) == 0
    check ciProcessesCommand(goodAuth, some(RunId), some(1239), false, true, asJson = true) == 0
    check ciTracesCommand(goodAuth, some(RunId), asJson = true) == 0

    let downloadedOut = tmpDir / "downloaded.trace"
    check ciDownloadCommand(goodAuth, RunId, TraceId, some(downloadedOut), false, asJson = true) == 0
    check fileExists(downloadedOut)
    check readFile(downloadedOut) == "TRACE_BYTES_12345"

    check ciCancelCommand(goodAuth, some(RunId), asJson = true) == 0
    check ciRetryCommand(goodAuth, RunId, asJson = true) == 0
    check ciInsightsCommand(goodAuth, none(string), asJson = true) == 0
    check ciTokenCommand(goodAuth, "list", none(string), none(string), some("acme-codetracer"), none(string), asJson = true) == 0
    check ciTokenCommand(goodAuth, "create", some("ci-bot"), some("ci:write,traces:upload"), some("acme-codetracer"), none(string), asJson = true) == 0
    check ciTokenCommand(goodAuth, "revoke", none(string), none(string), none(string), some(TokenId), asJson = true) == 0

    check stopFixtureServer(thr, gStopServer, baseUrl & "/_shutdown")

suite "ct ci exec --record attaches its recording":
  test "the attached trace is named after the recorded program, safely":
    check ciTraceFileName("tests/run_tests.py", "rec-1") == "run_tests.zip"
    check ciTraceFileName("/abs/path/app", "rec-1") == "app.zip"
    check ciTraceFileName("", "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c") ==
      "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c.zip"
    # A name that is not a safe basename never reaches the server.
    check ciTraceFileName(".hidden", "rec-1") == "rec-1.zip"
    check ciTraceFileName("we ird name", "rec-1") == "rec-1.zip"

suite "ct ci --record is documented":
  # The three texts a user reads: `--help` (the CLI description), the
  # machine-readable reference made from it, and the CLI reference pages.
  const
    Root = currentSourcePath().parentDir.parentDir.parentDir.parentDir
    Help = "Record the command with ct record and upload the recording to the CI run"

  test "the help text of exec and run says the recording is uploaded":
    var found: seq[string] = @[]
    for line in readFile(Root / "src/ct/cli/ct_cli_description.nim").splitLines():
      for flag in ["ciExecRecord", "ciRunRecord"]:
        if line.strip().startsWith("boolFlag " & flag & " "):
          # Long help texts are written as adjacent literals joined with `&`.
          if ("help = \"" & Help & "\"") in line.replace("\" & \"", ""):
            found.add(flag)
    check found == @["ciExecRecord", "ciRunRecord"]

  test "the generated reference carries the same text for both commands":
    let reference = readFile(Root / "docs/book-isonim/content/reference/ct_cli.cli.json")
    check reference.count("\"help\": \"" & Help & "\"") == 2

  test "both CLI reference pages describe the upload":
    for page in ["docs/book/src/reference/ct_cli.md",
                 "docs/book-isonim/content/reference/ct_cli.md"]:
      checkpoint(page)
      let text = readFile(Root / page).splitWhitespace().join(" ")
      check "With `--record`, `ct ci exec` and `ct ci run` record the command" in text
      check "`ct` uploads the recording to the CI run when the command ends" in text
