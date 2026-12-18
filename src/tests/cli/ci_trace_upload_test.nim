## src/tests/cli/ci_trace_upload_test.nim
##
## Trace upload for `ct ci`: the client registers a trace without choosing a
## storage key, receives a presigned `uploadUrl` with an `uploadUrlExpiresAt`
## expiry, and PUTs the bytes there.
##
## These suites pin that:
## - the registration request carries no `s3Key`;
## - `uploadUrl` and `uploadUrlExpiresAt` are read from the response;
## - the PUT is made only to an https URL (http only for loopback hosts) whose
##   expiry parses and lies in the future, and is refused otherwise without
##   any request being sent;
## - the PUT carries no Authorization header or cookie, does not follow
##   redirects, and delivers the exact bytes.
##
## They run against a real loopback HTTP server (std/asynchttpserver in a
## background thread), which records every request it receives.

import std/[asynchttpserver, asyncdispatch, atomics, httpclient, json, options,
            os, strutils, times, unittest]

import ../../ct/online_sharing/api_client
import ../../ct/ci/ci_api_client

const
  Jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEifQ.sig"
  RunId = "aaaa0002-0000-0000-0000-000000000046"
  Payload = "TRACE\x00\x01\x02BYTES\xff"

var
  gPort: Atomic[int]
  gStop: Atomic[bool]
  gRequests: Channel[string]

proc dotnetTimestamp(t: Time): string =
  ## The shape System.Text.Json gives a UTC `DateTimeOffset`.
  t.utc().format("yyyy-MM-dd'T'HH:mm:ss'.'ffffff") & "0+00:00"

proc registrationFor(recordingId: string, port: int): JsonNode =
  let base = "http://127.0.0.1:" & $port
  var url = base & "/put/" & recordingId
  var expires = dotnetTimestamp(getTime() + initDuration(minutes = 10))
  case recordingId
  of "r-expired": expires = (getTime() - initDuration(minutes = 1)).utc().format(
                    "yyyy-MM-dd'T'HH:mm:ss") & "Z"
  of "r-missing": expires = ""
  of "r-garbage": expires = "next tuesday"
  of "r-nooffset": expires = (getTime() + initDuration(minutes = 10)).utc().format(
                     "yyyy-MM-dd'T'HH:mm:ss")
  of "r-file": url = "file:///etc/hostname"
  of "r-remote": url = "http://example.invalid/put/r-remote"
  of "r-ftp": url = "ftp://127.0.0.1/put/r-ftp"
  of "r-redirect": url = base & "/redirect"
  else: discard
  result = %*{"id": "trace-" & recordingId, "runId": RunId, "fileName": "t.trace",
              "uploadUrl": url}
  if recordingId != "r-missing":
    result["uploadUrlExpiresAt"] = %expires

proc runServer() {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc cb(req: Request) {.async.} =
      let path = req.url.path
      gRequests.send($ %*{
        "method": $req.reqMethod, "path": path,
        "authorization": req.headers.getOrDefault("authorization").toString,
        "cookie": req.headers.getOrDefault("cookie").toString,
        "contentType": req.headers.getOrDefault("content-type").toString,
        "body": req.body,
      })
      let jsonHdrs = newHttpHeaders({"Content-Type": "application/json"})
      if path == "/_shutdown":
        gStop.store(true)
        await req.respond(Http200, "ok")
      elif req.reqMethod == HttpPost and path == "/api/v1/ci/runs/" & RunId & "/traces":
        let body = parseJson(req.body)
        if body.hasKey("s3Key"):
          await req.respond(Http400, $ %*{"code": "s3_key_server_assigned"}, jsonHdrs)
          return
        await req.respond(Http201,
          $registrationFor(body{"recordingId"}.getStr(), gPort.load()), jsonHdrs)
      elif req.reqMethod == HttpPut and path.startsWith("/put/"):
        await req.respond(Http200, "")
      elif path == "/redirect":
        await req.respond(Http307, "",
          newHttpHeaders({"Location": "http://127.0.0.1:" & $gPort.load() & "/put/redirected"}))
      else:
        await req.respond(Http404, "{}")
    server.listen(Port(0), "127.0.0.1")
    gPort.store(int(server.getPort()))
    var fut = server.acceptRequest(cb)
    while not gStop.load():
      poll(20)
      if fut.finished:
        fut = server.acceptRequest(cb)
    server.close()

proc drainRequests(): seq[JsonNode] =
  while true:
    let (ok, msg) = gRequests.tryRecv()
    if not ok: break
    result.add(parseJson(msg))

proc puts(reqs: seq[JsonNode]): seq[JsonNode] =
  for r in reqs:
    if r["method"].getStr() == $HttpPut: result.add(r)

proc refusedWith(body: proc (), code: string): bool =
  try:
    body()
    false
  except CIApiError as e:
    if e.errorCode != code:
      echo "unexpected error code ", e.errorCode, ": ", e.msg
    e.errorCode == code

suite "ct ci trace upload via presigned URL":
  gRequests.open()
  var thr: Thread[void]
  createThread(thr, runServer)
  for _ in 0 .. 200:
    if gPort.load() > 0: break
    sleep(10)
  let base = "http://127.0.0.1:" & $gPort.load()
  var client = initApiClient(base)
  # A bearer token configured on the API client's own HTTP client must not
  # reach the presigned upload.
  client.httpClient.headers = newHttpHeaders({"Authorization": "Bearer " & Jwt,
                                              "Cookie": "session=ci"})

  setup:
    discard drainRequests()

  test "the registration request carries no s3Key and the response yields uploadUrl and uploadUrlExpiresAt":
    let reg = uploadTraceMetadata(client, Jwt, RunId, "r-ok", "t.trace",
                                  Payload.len.int64, "sha256:" & repeat('0', 64))
    check reg.traceId == "trace-r-ok"
    check reg.uploadUrl == base & "/put/r-ok"
    check parseIsoTimestamp(reg.uploadUrlExpiresAt).isSome
    let reqs = drainRequests()
    check reqs.len == 1
    let sent = parseJson(reqs[0]["body"].getStr())
    check not sent.hasKey("s3Key")
    check sent["fileName"].getStr() == "t.trace"
    check reqs[0]["authorization"].getStr() == "Bearer " & Jwt

  test "a successful upload PUTs the exact bytes with no Authorization header or cookie":
    let reg = uploadTrace(client, Jwt, RunId, "r-ok", "t.trace", Payload)
    check reg.traceId == "trace-r-ok"
    let reqs = drainRequests()
    let p = puts(reqs)
    check p.len == 1
    check p[0]["path"].getStr() == "/put/r-ok"
    check p[0]["body"].getStr() == Payload
    check p[0]["authorization"].getStr() == ""
    check p[0]["cookie"].getStr() == ""
    check p[0]["contentType"].getStr() == "application/octet-stream"
    # The registration declared the matching size and SHA-256.
    let sent = parseJson(reqs[0]["body"].getStr())
    check sent["sizeBytes"].getInt() == Payload.len
    check sent["contentHash"].getStr().startsWith("sha256:")

  for (rid, code, label) in [
      ("r-expired", "upload_url_expired", "an expired upload URL"),
      ("r-missing", "upload_url_expiry_missing", "a missing expiry"),
      ("r-garbage", "upload_url_expiry_invalid", "an unparseable expiry"),
      ("r-nooffset", "upload_url_expiry_invalid", "an expiry without a UTC offset"),
      ("r-file", "unsupported_upload_url", "a file:// upload URL"),
      ("r-ftp", "unsupported_upload_url", "an ftp:// upload URL"),
      ("r-remote", "unsupported_upload_url", "a plain-http upload URL to a non-loopback host")]:
    test "the upload is refused without a PUT for " & label:
      check refusedWith(proc () =
        discard uploadTrace(client, Jwt, RunId, rid, "t.trace", Payload), code)
      check puts(drainRequests()).len == 0

  test "redirects from the upload URL are not followed":
    check refusedWith(proc () =
      discard uploadTrace(client, Jwt, RunId, "r-redirect", "t.trace", Payload),
      "upload_failed")
    let p = puts(drainRequests())
    check p.len == 1
    check p[0]["path"].getStr() == "/redirect"

  test "https and loopback http upload URLs pass validation; others do not":
    validatePresignedUploadUrl("https://bucket.example.com/k?X-Amz-Signature=x")
    validatePresignedUploadUrl("http://localhost:9000/k")
    validatePresignedUploadUrl("http://[::1]:9000/k")
    for bad in ["http://10.0.0.1/k", "http://127.0.0.1.example.com/k",
                "http://127.0.0.1@example.com/k", "file:///tmp/k", "s3://b/k",
                "https:///k", ""]:
      check refusedWith(proc () = validatePresignedUploadUrl(bad),
                        "unsupported_upload_url")

  test "expiry timestamps are parsed in ISO-8601 with an explicit offset":
    let t0 = parseIsoTimestamp("2026-12-17T10:00:00Z")
    check t0.isSome
    check parseIsoTimestamp("2026-12-17T10:00:00.1234567+00:00").get() ==
          t0.get() + initDuration(nanoseconds = 123456700)
    check parseIsoTimestamp("2026-12-17T12:00:00+02:00").get() == t0.get()
    check parseIsoTimestamp("2026-12-17T10:00:00").isNone
    check parseIsoTimestamp("2026-12-17 10:00:00Z").isNone
    check parseIsoTimestamp("2026-13-17T10:00:00Z").isNone
    check parseIsoTimestamp("").isNone

  test "an expiry less than the minimum remaining validity away is refused":
    let now = parseIsoTimestamp("2026-12-17T10:00:00Z").get()
    validateUploadUrlExpiry("2026-12-17T10:00:06Z", now)
    check refusedWith(proc () = validateUploadUrlExpiry("2026-12-17T10:00:05Z", now),
                      "upload_url_expired")
    check refusedWith(proc () = validateUploadUrlExpiry("2026-12-17T09:59:59Z", now),
                      "upload_url_expired")

  test "shut down fixture server":
    gStop.store(true)
    try:
      discard newHttpClient().get(base & "/_shutdown")
    except CatchableError:
      discard
    joinThread(thr)
    client.close()
