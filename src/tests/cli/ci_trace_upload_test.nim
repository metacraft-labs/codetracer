## src/tests/cli/ci_trace_upload_test.nim
##
## Trace upload for `ct ci`: the client registers a trace without choosing a
## storage key, receives a presigned `uploadUrl` with an `uploadUrlExpiresAt`
## expiry, and PUTs the bytes there.
##
## These suites pin that:
## - the registration request carries no `s3Key`;
## - `uploadUrl`, `uploadUrlExpiresAt` and `uploadHeaders` are read from the
##   response;
## - the PUT is made only to an https URL (http only for loopback hosts) whose
##   expiry parses and lies in the future, and only when `uploadHeaders` names
##   exactly `Content-Length` = the byte count and `x-amz-checksum-sha256` =
##   base64(SHA-256 of the bytes); it is refused otherwise without any
##   request being sent;
## - the PUT carries exactly those signed headers and no Authorization header
##   or cookie, does not follow redirects, and delivers the exact bytes;
## - a successful PUT is followed by `POST .../traces/{traceId}/confirm` with
##   the CI bearer token.
##
## They run against a real loopback HTTP server (std/asynchttpserver in a
## background thread), which records every request it receives.

import std/[asynchttpserver, asyncdispatch, atomics, base64, hashes, httpclient,
            json, options, os, strutils, times, unittest]
import nimcrypto/[sha2, hash]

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

proc traceIdFor(recordingId: string): string =
  ## A server-assigned trace id (a UUID) per recording id.
  if recordingId == "r-badid": return "../../evil"
  "cccc0000-0000-0000-0000-" & toLowerAscii(toHex(hash(recordingId), 12))

proc b64Sha256(bytes: string): string =
  base64.encode(sha256.digest(bytes).data)

proc signedHeadersFor(recordingId: string, sizeBytes: int, contentHash: string): JsonNode =
  ## What the server answers: the declared length and the base64 of the
  ## declared SHA-256 (`SingleObjectUploadHeaders.For`).
  var digest = newString(32)
  let hex = contentHash.replace("sha256:", "")
  for i in 0 ..< 32:
    digest[i] = char(parseHexInt(hex[2*i .. 2*i + 1]))
  let sum = base64.encode(digest)
  case recordingId
  of "r-nohdrs": newJNull()
  of "r-nosum": %*{"Content-Length": $sizeBytes}
  of "r-nolen": %*{"x-amz-checksum-sha256": sum}
  of "r-badsum": %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": b64Sha256("other")}
  of "r-badlen": %*{"Content-Length": $(sizeBytes + 1), "x-amz-checksum-sha256": sum}
  of "r-extrahdr": %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": sum,
                      "Authorization": "Bearer leak"}
  of "r-lowercase": %*{"content-length": $sizeBytes, "X-Amz-Checksum-Sha256": sum}
  else: %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": sum}

proc registrationFor(recordingId: string, sizeBytes: int, contentHash: string,
                     port: int): JsonNode =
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
  result = %*{"id": traceIdFor(recordingId), "runId": RunId, "fileName": "t.trace",
              "uploadUrl": url}
  if recordingId != "r-missing":
    result["uploadUrlExpiresAt"] = %expires
  let hdrs = signedHeadersFor(recordingId, sizeBytes, contentHash)
  if hdrs.kind != JNull:
    result["uploadHeaders"] = hdrs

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
        "contentLength": req.headers.getOrDefault("content-length").toString,
        "checksum": req.headers.getOrDefault("x-amz-checksum-sha256").toString,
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
          $registrationFor(body{"recordingId"}.getStr(), body{"sizeBytes"}.getInt(),
                           body{"contentHash"}.getStr(), gPort.load()), jsonHdrs)
      elif req.reqMethod == HttpPost and path.startsWith("/api/v1/ci/runs/" & RunId & "/traces/") and
           path.endsWith("/confirm"):
        # As the server: a CI token is required; 204 No Content.
        if req.headers.getOrDefault("authorization").toString != "Bearer " & Jwt:
          await req.respond(Http401, "{}", jsonHdrs)
        else:
          await req.respond(Http204, "")
      elif req.reqMethod == HttpPut and path.startsWith("/put/"):
        # As the store: the signed length and checksum must match the body.
        if req.headers.getOrDefault("content-length").toString != $req.body.len or
           req.headers.getOrDefault("x-amz-checksum-sha256").toString != b64Sha256(req.body):
          await req.respond(Http403, "SignatureDoesNotMatch")
        else:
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

proc confirms(reqs: seq[JsonNode]): seq[JsonNode] =
  for r in reqs:
    if r["method"].getStr() == $HttpPost and r["path"].getStr().endsWith("/confirm"):
      result.add(r)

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

  test "the registration request carries no s3Key and the response yields uploadUrl, uploadUrlExpiresAt and uploadHeaders":
    let reg = uploadTraceMetadata(client, Jwt, RunId, "r-ok", "t.trace",
                                  Payload.len.int64, "sha256:" & repeat('0', 64))
    check reg.traceId == traceIdFor("r-ok")
    check reg.uploadUrl == base & "/put/r-ok"
    check parseIsoTimestamp(reg.uploadUrlExpiresAt).isSome
    check reg.uploadHeaders.len == 2
    check ("Content-Length", $Payload.len) in reg.uploadHeaders
    check ("x-amz-checksum-sha256", base64.encode(newString(32))) in reg.uploadHeaders
    let reqs = drainRequests()
    check reqs.len == 1
    let sent = parseJson(reqs[0]["body"].getStr())
    check not sent.hasKey("s3Key")
    check sent["fileName"].getStr() == "t.trace"
    check reqs[0]["authorization"].getStr() == "Bearer " & Jwt

  for rid in ["r-ok", "r-lowercase"]:
    test "a successful upload PUTs the exact bytes with the signed headers, no credential, then confirms (" & rid & ")":
      let reg = uploadTrace(client, Jwt, RunId, rid, "t.trace", Payload)
      check reg.traceId == traceIdFor(rid)
      let reqs = drainRequests()
      check reqs.len == 3
      # Order: register, PUT, confirm.
      check reqs[0]["method"].getStr() == $HttpPost
      check reqs[1]["method"].getStr() == $HttpPut
      check reqs[2]["path"].getStr() ==
        "/api/v1/ci/runs/" & RunId & "/traces/" & traceIdFor(rid) & "/confirm"
      let p = puts(reqs)
      check p.len == 1
      check p[0]["path"].getStr() == "/put/" & rid
      check p[0]["body"].getStr() == Payload
      check p[0]["contentLength"].getStr() == $Payload.len
      check p[0]["checksum"].getStr() == b64Sha256(Payload)
      check p[0]["authorization"].getStr() == ""
      check p[0]["cookie"].getStr() == ""
      check p[0]["contentType"].getStr() == ""   # only the signed headers
      let c = confirms(reqs)
      check c.len == 1
      check c[0]["method"].getStr() == $HttpPost
      check c[0]["authorization"].getStr() == "Bearer " & Jwt
      # The registration declared the matching size and SHA-256.
      let sent = parseJson(reqs[0]["body"].getStr())
      check sent["sizeBytes"].getInt() == Payload.len
      check sent["contentHash"].getStr().startsWith("sha256:")

  for (rid, code, label) in [
      ("r-nohdrs", "upload_headers_missing", "no uploadHeaders"),
      ("r-nosum", "upload_headers_missing", "uploadHeaders without x-amz-checksum-sha256"),
      ("r-nolen", "upload_headers_missing", "uploadHeaders without Content-Length"),
      ("r-badsum", "upload_headers_mismatch", "a checksum of other bytes"),
      ("r-badlen", "upload_headers_mismatch", "a Content-Length that is not the byte count"),
      ("r-extrahdr", "upload_headers_invalid", "an extra, unsigned header"),
      ("r-badid", "invalid_trace_id", "a trace id that is not a UUID")]:
    test "the upload is refused without a PUT or confirm for " & label:
      check refusedWith(proc () =
        discard uploadTrace(client, Jwt, RunId, rid, "t.trace", Payload), code)
      let reqs = drainRequests()
      check reqs.len == 1               # the registration only
      check puts(reqs).len == 0
      check confirms(reqs).len == 0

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
      let reqs = drainRequests()
      check puts(reqs).len == 0
      check confirms(reqs).len == 0

  test "redirects from the upload URL are not followed":
    check refusedWith(proc () =
      discard uploadTrace(client, Jwt, RunId, "r-redirect", "t.trace", Payload),
      "upload_failed")
    let reqs = drainRequests()
    let p = puts(reqs)
    check p.len == 1
    check p[0]["path"].getStr() == "/redirect"
    check confirms(reqs).len == 0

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
