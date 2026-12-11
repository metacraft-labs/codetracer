## A stand-in for the sharing service on a loopback socket, for the suites
## that have to see WHERE a command (`ct download`, `ct upload`,
## `ct activate`, ...) sends a request and WHAT it sends with it — above all,
## which host receives a credential, in the `Authorization` header, the query
## or the body.
##
## Several stand-ins run at once (`MaxFakeServices`), each on its own port
## with its own request log, so a suite can name one of them the configured
## service and another one a host the user never configured, and then assert
## on both logs.
##
## The boundary is real: a socket, HTTP/1.1 framing, the same requests the
## shipped client sends. It answers:
##
## * `GET /api/v1/tenants` — one tenant, slug `acme`;
## * `GET /api/v1/{collection}/{id}/download-url` — `404` for the kind-neutral
##   `artifacts/` collection and for `review-datasets/` (as the deployed
##   service does today), and a download URL on this same stand-in for
##   `traces/`, which makes the artifact a recording;
## * `GET /object/{id}` — the payload the suite gave `startFakeSharingService`;
## * a single-file upload: `POST /api/v1/tenants/{tenant}/{collection}/upload-url`
##   (an upload URL on this stand-in, echoing the id the body names),
##   `PUT /upload/{n}` (an `ETag`) and
##   `POST /api/v1/{collection}/{id}/confirm-upload`. The upload-session API is
##   answered `404`, as an older service does, so a sliced recording takes
##   the single-file path;
## * `GET /api/v1/billing/license` and `POST /api/v1/license/issue` (a blob
##   long enough to be a license file);
## * `GET /api/v1/ci/runs/{id}` — a running CI run;
## * `GET /{FakeDeleteApi}` — the shared-trace delete.
##
## Every other request is answered `404` and still recorded.
##
## This module is a test helper, not a suite: the lanes discover suites by
## the `*_test.nim` / `test_*.nim` names, and this file has neither.

import std/[json, locks, net, os, strutils]

const
  MaxFakeServices* = 4
  FakeTenantId* = "0194a000-2222-7abc-8def-000000000002"
  FakeOrgSlug* = "acme"
  FakeLicenseTier* = "fake-tier"
  FakeDeleteApi* = "delete-shared"
  FakeLicenseBlob* = "CTL\x01" & repeat('L', 96)
    ## What `license/issue` returns: longer than the 74 bytes `ct activate`
    ## requires of a license file.

type
  RecordedRequest* = object
    httpMethod*: string
    path*: string
    authorization*: string
      ## The `Authorization` header as received, or "" when there was none.
    body*: string
      ## The request body as received.

  FakeSharingService* = object
    slot*: int

var
  serviceLocks: array[MaxFakeServices, Lock]
  serviceRequests: array[MaxFakeServices, seq[RecordedRequest]]
  servicePayloads: array[MaxFakeServices, string]
  servicePorts: array[MaxFakeServices, int]
  serviceReady: array[MaxFakeServices, bool]
  serviceStopping: array[MaxFakeServices, bool]
  serviceInUse: array[MaxFakeServices, bool]
  serviceWorkers: array[MaxFakeServices, Thread[int]]

proc port*(service: FakeSharingService): int =
  servicePorts[service.slot]

proc baseUrl*(service: FakeSharingService): string =
  ## The stand-in's origin, the way a user would configure it as the API base.
  "http://127.0.0.1:" & $service.port

proc shareLink*(service: FakeSharingService, artifactId: string,
    orgSlug = FakeOrgSlug): string =
  ## A share link issued on this stand-in (a self-hosted deployment issues
  ## its links on its own base).
  service.baseUrl & "/" & orgSlug & "/" & artifactId & "/download"

proc echoedId(body: string): string =
  ## The id an upload-url request names (`recordingId`, else `artifactId`).
  try:
    let node = parseJson(body)
    result = node{"recordingId"}.getStr()
    if result.len == 0:
      result = node{"artifactId"}.getStr()
  except CatchableError:
    result = ""

proc answer(slot: int, httpMethod, path, body: string):
    tuple[status: int, payload, headers: string] {.gcsafe.} =
  {.cast(gcsafe).}:
    let origin = "http://127.0.0.1:" & $servicePorts[slot]
    let bare = path.split('?')[0].strip(chars = {'/'})
    let parts = bare.split('/')
    if httpMethod == "GET" and parts.len == 2 and parts[0] == "object":
      withLock serviceLocks[slot]:
        return (200, servicePayloads[slot], "")
    if httpMethod == "PUT" and parts.len == 2 and parts[0] == "upload":
      return (200, "", "ETag: \"fake-etag-" & parts[1] & "\"\c\L")
    if httpMethod == "GET" and bare == FakeDeleteApi:
      return (200, "{}", "")
    if parts.len >= 3 and parts[0] == "api" and parts[1] == "v1":
      let api = parts[2 .. ^1]
      if api == @["tenants"]:
        return (200, $ %*{"tenants": [{
          "tenantId": FakeTenantId,
          "displayName": "Acme",
          "slug": FakeOrgSlug,
          "role": "member"}]}, "")
      if api.len == 3 and api[2] == "download-url" and api[0] == "traces":
        return (200, $ %*{
          "downloadUrl": origin & "/object/" & api[1],
          "expiresAt": ""}, "")
      if httpMethod == "POST" and api.len == 4 and api[0] == "tenants" and
          api[3] == "upload-url":
        let id = echoedId(body)
        return (200, $ %*{
          "recordingId": (if api[2] == "traces": id else: ""),
          "artifactId": id,
          "uploadUrl": origin & "/upload/" & (if id.len > 0: id else: "part"),
          "expiresAt": ""}, "")
      if httpMethod == "POST" and api.len == 3 and api[2] == "confirm-upload":
        return (200, "{}", "")
      if httpMethod == "GET" and api == @["billing", "license"]:
        return (200, $ %*{"licenseInfo": FakeLicenseTier}, "")
      if httpMethod == "POST" and api == @["license", "issue"]:
        return (200, FakeLicenseBlob, "")
      if httpMethod == "GET" and api.len == 3 and api[0] == "ci" and
          api[1] == "runs":
        return (200, $ %*{"id": api[2], "status": "running"}, "")
    (404, "{}", "")

proc serviceThread(slot: int) {.thread.} =
  {.cast(gcsafe).}:
    var listener = newSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(0), "127.0.0.1")
    listener.listen()
    servicePorts[slot] = listener.getLocalAddr()[1].int
    serviceReady[slot] = true
    while not serviceStopping[slot]:
      var client: Socket
      try:
        listener.accept(client)
      except CatchableError:
        break
      try:
        var requestLine = ""
        client.readLine(requestLine)
        let head = requestLine.strip().split(' ')
        if head.len < 2:
          client.close()
          continue
        var contentLength = 0
        var authorization = ""
        while true:
          var header = ""
          client.readLine(header)
          let trimmed = header.strip()
          if trimmed.len == 0:
            break
          let lowered = trimmed.toLowerAscii()
          if lowered.startsWith("content-length:"):
            contentLength = parseInt(trimmed.split(':')[1].strip())
          elif lowered.startsWith("authorization:"):
            authorization = trimmed["authorization:".len .. ^1].strip()
        var body = ""
        if contentLength > 0:
          body = client.recv(contentLength, timeout = 10_000)
        if not serviceStopping[slot]:
          withLock serviceLocks[slot]:
            serviceRequests[slot].add RecordedRequest(httpMethod: head[0],
              path: head[1], authorization: authorization, body: body)
        let reply = answer(slot, head[0], head[1], body)
        client.send("HTTP/1.1 " & $reply.status & " " &
          (if reply.status == 200: "OK" else: "Not Found") & "\c\L" &
          reply.headers &
          "Content-Length: " & $reply.payload.len & "\c\L" &
          "Connection: close\c\L\c\L" & reply.payload)
      except CatchableError:
        discard
      finally:
        client.close()
    listener.close()

proc startFakeSharingService*(payload: string): FakeSharingService =
  ## Start a stand-in in the first free slot; it serves `payload` as every
  ## object. Fails the suite (`doAssert`) when no slot is free or the socket
  ## does not come up.
  var slot = -1
  for i in 0 ..< MaxFakeServices:
    if not serviceInUse[i]:
      slot = i
      break
  doAssert slot >= 0, "every fake sharing service slot is in use"
  serviceInUse[slot] = true
  initLock(serviceLocks[slot])
  withLock serviceLocks[slot]:
    serviceRequests[slot] = @[]
    servicePayloads[slot] = payload
  serviceReady[slot] = false
  serviceStopping[slot] = false
  createThread(serviceWorkers[slot], serviceThread, slot)
  var waited = 0
  while not serviceReady[slot] and waited < 5_000:
    sleep(5)
    waited += 5
  doAssert serviceReady[slot], "the fake sharing service did not start"
  FakeSharingService(slot: slot)

proc stop*(service: FakeSharingService) =
  ## Stop the stand-in and free its slot.
  let slot = service.slot
  serviceStopping[slot] = true
  # Unblock the accept loop with one last connection, which is not recorded.
  try:
    let poke = newSocket()
    poke.connect("127.0.0.1", Port(servicePorts[slot]))
    poke.send("GET /stop HTTP/1.1\c\LContent-Length: 0\c\L\c\L")
    poke.close()
  except CatchableError:
    discard
  joinThread(serviceWorkers[slot])
  serviceInUse[slot] = false

proc requests*(service: FakeSharingService): seq[RecordedRequest] =
  ## Every request the stand-in received so far, in arrival order.
  withLock serviceLocks[service.slot]:
    result = serviceRequests[service.slot]

proc clearRequests*(service: FakeSharingService) =
  withLock serviceLocks[service.slot]:
    serviceRequests[service.slot] = @[]

proc requestsCarrying*(service: FakeSharingService,
    credential: string): seq[RecordedRequest] =
  ## The requests that carry `credential` anywhere: in the `Authorization`
  ## header, the path or query, or the body.
  for request in service.requests:
    if credential.len > 0 and (credential in request.authorization or
        credential in request.path or credential in request.body):
      result.add request

proc describe*(requests: seq[RecordedRequest]): string =
  ## One line per request, for a failure message.
  for request in requests:
    result.add request.httpMethod & " " & request.path &
      (if request.authorization.len > 0: "  [Authorization: " &
        request.authorization & "]" else: "") & "\n"
