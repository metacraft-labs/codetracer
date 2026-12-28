## Fetching what a server names, with a byte limit and without following redirects.
##
## A download URL handed out by a server (a presigned object-store URL, a CI
## trace URL, a shared artifact's URL) is checked before it is fetched:
## `https://`, or `http://` only to a loopback host, with no credentials in
## the URL (`downloadUrlProblem`). The fetch then follows no redirect: a 3xx
## answer names a URL that was never checked, so it is refused
## (`drRedirect`).
##
## The body is never held in memory as a whole. `streamDownload` hands it to a
## sink in chunks of at most `DownloadChunkBytes`, and stops with `drTooLarge`
## as soon as the next chunk would take the total past `maxBytes`. A declared
## `Content-Length` above the limit is refused before any of the body is read.
## Bodies in the chunked transfer coding (RFC 9112 §7.1) and bodies that end
## when the connection closes are counted the same way.
##
## A download also has a deadline for its body as a whole
## (`DefaultDownloadDeadlineMs`, 2 hours, unless the caller names another):
## each read of the body is given at most the time left until the deadline,
## and at most `DownloadReadTimeoutMs`, and a body still coming at the
## deadline is refused (`drTimeout`), however steadily its bytes arrive.
##
## The response head comes from `std/httpclient` (with `getBody` off) and the
## body is read here, from the client's own socket, so that each of its bytes
## is counted against the limit as it arrives.
##
## `boundedRequest` is the same exchange for any request a client makes: it
## follows no redirect (a 3xx is returned like any other status), reads the
## status with `statusCodeOf`, keeps a 2xx body only up to the caller's limit
## and of any other answer only the first `MaxErrorTextBytes`, and refuses a
## body still coming at its deadline. It leaves the URL rule to each caller.
## `boundedRequestAsync` is the same for a caller on the event loop; there the
## deadline also bounds connecting (to each of the host's addresses in turn),
## the TLS handshake and the head. Resolving the host's name is a blocking
## call that no deadline here bounds.

import std/[asyncdispatch, asyncnet, httpclient, importutils, monotimes, net, os, strutils, times, uri]
when defined(posix):
  import std/posix except mkdtemp
  import ../../common/posix_mkdtemp
else:
  import std/tempfiles

when defined(ssl):
  import ../../common/tls_peer_name

type
  DownloadRefusal* = enum
    drUrl        ## the URL is not https (http only for loopback) or carries credentials
    drRedirect   ## the server answered with a redirect
    drStatus     ## the server answered with a status other than 2xx
    drTooLarge   ## the body is larger than the limit
    drTruncated  ## the body ended before its declared length
    drProtocol   ## the response cannot be read (bad framing, unsupported coding)
    drTimeout    ## the body was still coming when the download's deadline passed

  DownloadRefused* = object of CatchableError
    ## Raised by `streamDownload` and `boundedRequest`. Nothing the sink was
    ## given is complete: the caller discards what it wrote.
    refusal*: DownloadRefusal
    status*: int    ## the HTTP status, when one was received

const
  DownloadChunkBytes* = 64 * 1024
  DefaultMaxDownloadBytes* = 64'i64 * 1024 * 1024 * 1024
    ## 64 GiB: the limit when the caller knows no better one.
  DownloadReadTimeoutMs* = 120_000
    ## How long one read of the body may wait for data.
  DefaultDownloadDeadlineMs* = 2 * 60 * 60 * 1000
    ## 2 hours: how long a whole download may take when the caller knows no
    ## better deadline.
  DefaultRequestDeadlineMs* = 5 * 60 * 1000
    ## 5 minutes: how long after sending its request `boundedRequest` may
    ## still be reading the body, when the caller knows no better deadline.
  MaxErrorTextBytes* = 4 * 1024
    ## How much of the body of an answer other than 2xx `boundedRequest` reads
    ## and keeps: enough for an error message.
  MaxSmallAnswerBytes* = 1024 * 1024
    ## 1 MiB: the limit for an answer that is a short document, such as a
    ## status, a token grant or a discovery document.
  MaxApiAnswerBytes* = 16 * 1024 * 1024
    ## 16 MiB: the limit for the JSON answer of a service's API.

proc refuse(refusal: DownloadRefusal, msg: string, status = 0) {.noreturn.} =
  let e = newException(DownloadRefused, msg)
  e.refusal = refusal
  e.status = status
  raise e

proc refusePastDeadline(what: string, deadlineMs: int) {.noreturn.} =
  refuse(drTimeout, "The " & what & " was still coming after its deadline of " &
    $deadlineMs & " ms; nothing was kept.")

proc isLoopbackHost*(host: string): bool =
  ## 127.0.0.1, ::1 (bracketed or not) and localhost.
  let h = host.strip(chars = {'[', ']'}).toLowerAscii()
  h == "127.0.0.1" or h == "::1" or h == "localhost"

proc downloadUrlProblem*(url: string): string =
  ## Empty when `url` may be fetched: an absolute `https://` URL, or `http://`
  ## to a loopback host, with a host, without a user name or password, with
  ## no whitespace or control character, and with a port, if any, of 1 to
  ## 65535. Otherwise the reason it may not.
  for c in url:
    if ord(c) <= 0x20 or ord(c) == 0x7F:
      return "the download URL contains whitespace or a control character"
  var u: Uri
  try:
    u = parseUri(url)
  except CatchableError:
    return "the download URL is not a valid URL"
  let scheme = u.scheme.toLowerAscii()
  if u.hostname.len == 0:
    return "the download URL has no host"
  if u.username.len > 0 or u.password.len > 0:
    return "the download URL carries credentials"
  if u.port.len > 0 and (u.port.len > 5 or not u.port.allCharsInSet(Digits) or
                         parseInt(u.port) notin 1 .. 65535):
    return "the download URL has an invalid port"
  if scheme == "https" or (scheme == "http" and isLoopbackHost(u.hostname)):
    return ""
  "download URLs must use https (http only for loopback), not '" &
    (if scheme.len > 0: scheme else: "<none>") & "://" & u.hostname & "'"

proc statusCodeOf*(response: Response | AsyncResponse): int =
  ## The number the first three digits of `response`'s status line make, or 0
  ## when the line does not start with three digits followed by a space or its
  ## end. Any number a server sends is accepted here.
  let s = response.status
  if s.len < 3 or not s[0 .. 2].allCharsInSet(Digits) or (s.len > 3 and s[3] != ' '):
    return 0
  parseInt(s[0 .. 2])

proc newPrivateTempDir*(prefix: string, parent = getTempDir()): string =
  ## A new, empty directory in `parent` (by default the system temporary
  ## folder) whose name cannot be guessed and that only the current user can
  ## enter (mode 0700 on POSIX, made by `mkdtemp`). `parent` is created if
  ## missing. The directory is the caller's: nothing here removes it.
  createDir(parent)
  when defined(posix):
    var path = parent / (prefix & "XXXXXX")
    if mkdtemp(path.cstring).isNil:
      raiseOSError(osLastError(), path)
    path
  else:
    createTempDir(prefix, "", parent)

template removingOnRaise*(dir: string, body: untyped) =
  ## Runs `body`, the work done in `dir` (a folder `newPrivateTempDir` made
  ## for it). When `body` raises, `dir` and everything in it are removed
  ## before the exception goes on; when `body` ends, or returns, `dir` is the
  ## caller's to remove.
  try:
    body
  except CatchableError as e:
    try: removeDir(dir) except CatchableError: discard
    raise e

when defined(ssl):
  proc boundContext(url, caFile: string): SslContext =
    ## `contextForUrl`, with a name that cannot be bound refused like a URL.
    try:
      contextForUrl(url, caFile)
    except PeerNameError as e:
      refuse(drUrl, e.msg)

proc newDownloadClient*(url: string; timeoutMs = DownloadReadTimeoutMs;
                        caFile = ""): HttpClient =
  ## An HTTP client for `url`'s host that follows no redirect. For `https` it
  ## verifies the server's certificate (against `caFile` when one is named,
  ## else the system's store) and accepts only a certificate for that host
  ## (`tls_peer_name.contextForUrl`), checked during the handshake, before
  ## any of a request is sent. It carries no credential of any other client.
  when defined(ssl):
    newHttpClient(maxRedirects = 0, sslContext = boundContext(url, caFile),
                  timeout = timeoutMs)
  else:
    newHttpClient(maxRedirects = 0, timeout = timeoutMs)

proc newAsyncDownloadClient(url, caFile: string): AsyncHttpClient =
  ## `newDownloadClient` for the event loop.
  when defined(ssl):
    newAsyncHttpClient(maxRedirects = 0, sslContext = boundContext(url, caFile))
  else:
    newAsyncHttpClient(maxRedirects = 0)

proc parseDeclaredLength(value: string): int64 =
  ## A `Content-Length` value: decimal digits only, at most 18 of them.
  let v = value.strip()
  if v.len == 0 or v.len > 18 or not v.allCharsInSet(Digits):
    refuse(drProtocol, "the server sent an invalid Content-Length: " & v.escape)
  parseBiggestInt(v).int64

proc parseChunkSize(line: string): int64 =
  ## The size line of one chunk: hex digits, optionally followed by `;ext`.
  var digits = line.strip(leading = false, chars = {'\r', '\n'})
  let semi = digits.find(';')
  if semi >= 0:
    digits = digits[0 ..< semi]
  digits = digits.strip(chars = {' ', '\t'})
  if digits.len == 0 or digits.len > 15 or not digits.allCharsInSet(HexDigits):
    refuse(drProtocol, "the server sent an invalid chunk size")
  fromHex[int64](digits)

type
  ExchangeOf[C] = ref object
    ## One request on its own client, and the reading of its answer.
    what: string          ## "download" or "answer", for messages
    client: C
    code: int
    status: string        ## the status line after the HTTP version
    headers: HttpHeaders
    started: MonoTime
    deadlineMs: int
    total: int64          ## body bytes passed on so far
    kept: string          ## the body, when no sink takes it
  Exchange = ExchangeOf[HttpClient]
  AsyncExchange = ExchangeOf[AsyncHttpClient]

proc remainingMs(x: ExchangeOf): int64 =
  x.deadlineMs.int64 - (getMonoTime() - x.started).inMilliseconds

proc readWait(x: ExchangeOf): int =
  ## How long the next read may wait: the read timeout, cut to the time left
  ## before the deadline.
  let left = x.remainingMs()
  if left <= 0:
    refusePastDeadline(x.what, x.deadlineMs)
  int(min(left, DownloadReadTimeoutMs.int64))

proc refuseIfPastDeadline(x: ExchangeOf) =
  if x.remainingMs() <= 0:
    refusePastDeadline(x.what, x.deadlineMs)

proc take(x: Exchange | AsyncExchange, n: int64): Future[string] {.multisync.} =
  ## Reads exactly `n` bytes (fewer only if the peer closes).
  privateAccess(HttpClientBase)
  let wait = x.readWait()
  when x is Exchange:
    try:
      result = x.client.socket.recv(int(n), wait)
    except TimeoutError as e:
      x.refuseIfPastDeadline()
      raise e
  else:
    let piece = x.client.socket.recv(int(n))
    if not await piece.withTimeout(wait):
      x.refuseIfPastDeadline()
      raise newException(TimeoutError, "Call to 'recv' timed out.")
    result = piece.read()

proc takeLine(x: Exchange | AsyncExchange): Future[string] {.multisync.} =
  privateAccess(HttpClientBase)
  let wait = x.readWait()
  when x is Exchange:
    try:
      result = x.client.socket.recvLine(wait)
    except TimeoutError as e:
      x.refuseIfPastDeadline()
      raise e
  else:
    let line = x.client.socket.recvLine()
    if not await line.withTimeout(wait):
      x.refuseIfPastDeadline()
      raise newException(TimeoutError, "Call to 'readLine' timed out.")
    result = line.read()

proc wanted(x: ExchangeOf, maxBytes: int64, cut: bool): int64 =
  ## How many bytes the next read asks for: a chunk, and with `cut` no more
  ## than the limit still leaves room for.
  if cut: min(DownloadChunkBytes.int64, maxBytes - x.total)
  else: DownloadChunkBytes.int64

proc tooLarge(what: string, maxBytes: int64) {.noreturn.} =
  refuse(drTooLarge, "The " & what & " is larger than its limit of " &
    $maxBytes & " bytes; nothing was kept.")

proc readBody(x: Exchange | AsyncExchange, httpMethod: HttpMethod,
              maxBytes: int64, cut: bool,
              sink: proc (chunk: string) {.closure.}): Future[bool] {.multisync.} =
  ## Passes the body of `x`'s answer to `sink` (or keeps it in `x.kept` when
  ## `sink` is nil), never a byte past `maxBytes`. A body longer than that is
  ## refused (`drTooLarge`, naming the limit). With `cut`, no byte past
  ## `maxBytes` is even read: reading stops at the limit, and the result is
  ## true when it stopped there (the body may have had more).
  var stopped = false
  template deliver(data: string) =
    ## Sets `stopped` when the limit ends the body here (only with `cut`).
    let piece = data
    var room = piece.len.int64
    if x.total + room > maxBytes:
      if not cut:
        tooLarge(x.what, maxBytes)
      room = maxBytes - x.total
      stopped = true
    if room > 0:
      x.total += room
      let given = if room == piece.len.int64: piece else: piece[0 ..< int(room)]
      if sink.isNil: x.kept.add given
      else: sink(given)

  if seq[string](x.headers.getOrDefault("Transfer-Encoding")).len > 1:
    refuse(drProtocol, "the server sent more than one Transfer-Encoding")
  let codingHeader: string = x.headers.getOrDefault("Transfer-Encoding")
  let coding = codingHeader.strip().toLowerAscii()
  let lengthHeader: string = x.headers.getOrDefault("Content-Length")
  if x.code == 204 or x.code == 304 or x.code < 200 or httpMethod == HttpHead:
    return false
  if coding.len > 0:
    if coding != "chunked":
      refuse(drProtocol, "unsupported Transfer-Encoding: " & coding.escape)
    while true:
      let size = parseChunkSize(await x.takeLine())
      if size == 0:
        break
      if x.total + size > maxBytes and not cut:
        tooLarge(x.what, maxBytes)
      var left = size
      while left > 0:
        if cut and x.total >= maxBytes:
          return true
        let part = await x.take(min(left, x.wanted(maxBytes, cut)))
        if part.len == 0:
          refuse(drTruncated, "The " & x.what & " ended inside a chunk.")
        deliver(part)
        if stopped:
          return true
        left -= part.len.int64
      if cut and x.total >= maxBytes:
        return true
      if (await x.take(2)) != "\r\n":
        refuse(drProtocol, "a chunk is not followed by CRLF")
  elif lengthHeader.len > 0:
    if seq[string](x.headers.getOrDefault("Content-Length")).len > 1:
      refuse(drProtocol, "the server sent more than one Content-Length")
    let declared = parseDeclaredLength(lengthHeader)
    if declared > maxBytes and not cut:
      refuse(drTooLarge, "The " & x.what & " declares " & $declared &
        " bytes, more than its limit of " & $maxBytes & "; nothing was fetched.")
    var left = declared
    while left > 0:
      if cut and x.total >= maxBytes:
        return true
      let part = await x.take(min(left, x.wanted(maxBytes, cut)))
      if part.len == 0:
        refuse(drTruncated, "The " & x.what & " ended after " & $x.total & " of " &
          $declared & " bytes.")
      deliver(part)
      if stopped:
        return true
      left -= part.len.int64
  else:
    # No length and no coding: the body ends when the server closes.
    while true:
      if cut and x.total >= maxBytes:
        return true
      let want = x.wanted(maxBytes, cut)
      let part = await x.take(want)
      if part.len == 0:
        break
      deliver(part)
      if stopped:
        return true
      if part.len < want:
        break
  return false

proc checkedRequest(url: string, maxBytes: int64, deadlineMs: int) =
  ## Refuses what the request cannot be made with: a negative limit, a
  ## deadline that is not positive, a port that is not a number from 1 to
  ## 65535 (which `std/httpclient` would turn into a Defect).
  let port = parseUri(url).port
  if port.len > 0 and (port.len > 5 or not port.allCharsInSet(Digits) or
                       parseInt(port) notin 1 .. 65535):
    refuse(drUrl, "the URL's port " & port.escape & " is not a number from 1 to 65535")
  if maxBytes < 0:
    refuse(drTooLarge, "the answer's limit is negative")
  if deadlineMs < 1:
    refuse(drTimeout, "the answer deadline is not positive")

proc readHead[R](x: ExchangeOf, resp: R) =
  # The status line is the server's: read its code here rather than through
  # `resp.code`, whose conversion rejects codes outside 0..599 with a Defect.
  x.code = statusCodeOf(resp)
  if x.code == 0:
    refuse(drProtocol, "the server sent an invalid status line")
  x.status = resp.status
  x.headers = resp.headers

proc openExchange(what, url: string, httpMethod: HttpMethod, body: string,
                  headers: HttpHeaders, deadlineMs: int,
                  caFile: string): Exchange =
  ## Sends the request and reads the answer's status line and headers.
  if deadlineMs < 1:
    refuse(drTimeout, "the " & what & " deadline is not positive")
  result = Exchange(what: what, started: getMonoTime(), deadlineMs: deadlineMs)
  result.client = newDownloadClient(url, min(DownloadReadTimeoutMs, deadlineMs), caFile)
  try:
    privateAccess(HttpClientBase)
    result.client.getBody = false
    let resp = result.client.request(url, httpMethod = httpMethod, body = body,
      headers = (if headers.isNil: newHttpHeaders() else: headers))
    result.readHead(resp)
  except CatchableError as e:
    result.client.close()
    raise e

proc streamDownload*(url: string, maxBytes: int64,
                     sink: proc (chunk: string) {.closure.},
                     headers: HttpHeaders = nil,
                     deadlineMs = DefaultDownloadDeadlineMs): int64 =
  ## GETs `url` and passes its body to `sink`, returning its length.
  ## Raises `DownloadRefused` when `url` fails `downloadUrlProblem`, when the
  ## answer is a redirect or not 2xx, when the body exceeds `maxBytes` (the
  ## sink is never given a byte past the limit), when the body is cut short
  ## or badly framed, or when it is still coming `deadlineMs` after the
  ## request was made. Exceptions raised by `sink` propagate.
  let problem = downloadUrlProblem(url)
  if problem.len > 0:
    refuse(drUrl, "Refusing to download: " & problem & ".")
  if maxBytes < 0:
    refuse(drTooLarge, "the download limit is negative")
  let x = openExchange("download", url, HttpGet, "", headers, deadlineMs, "")
  defer: x.client.close()
  if x.code >= 300 and x.code < 400:
    refuse(drRedirect, "Refusing to follow a redirect (HTTP " & $x.code &
      ") from the download URL: redirects are not followed.", x.code)
  if x.code < 200 or x.code >= 300:
    refuse(drStatus, "The download failed: HTTP " & $x.code & ".", x.code)
  discard readBody(x, HttpGet, maxBytes, cut = false, sink = sink)
  x.total

type
  BoundedResponse* = object
    ## An answer `boundedRequest` read.
    code*: int             ## the status code (`statusCodeOf`), any number
    status*: string        ## the status line after the HTTP version, as sent
    headers*: HttpHeaders
    body*: string          ## the body: of a 2xx answer, empty when a sink took
                           ## it; of any other, its first `MaxErrorTextBytes`
    bodyCut*: bool         ## reading an answer other than 2xx stopped at
                           ## `MaxErrorTextBytes`: it may have had more

proc boundedRequest*(url: string, maxBytes: int64, httpMethod = HttpGet,
                     body = "", headers: HttpHeaders = nil,
                     deadlineMs = DefaultRequestDeadlineMs,
                     caFile = "",
                     sink: proc (chunk: string) {.closure.} = nil): BoundedResponse =
  ## Sends one request to `url`, as given (each caller keeps its own rule for
  ## the URLs it accepts), and reads the answer:
  ## * no redirect is followed: a 3xx is returned like any other status;
  ## * the status is read with `statusCodeOf`, so any number is returned; a
  ##   status line that holds none is refused (`drProtocol`);
  ## * the body of a 2xx answer may be at most `maxBytes` long (`drTooLarge`,
  ##   naming the limit); with `sink` it is passed to it in chunks instead of
  ##   kept. Of any other answer, only the first `MaxErrorTextBytes` are read;
  ## * each read of the answer waits at most `DownloadReadTimeoutMs` (or
  ##   `deadlineMs`, when that is shorter), and a body still coming
  ##   `deadlineMs` after the request was sent is refused (`drTimeout`).
  ## Headers go with this one request only. For `https` the server's
  ## certificate is verified (against `caFile` when one is named, else the
  ## system's store) and must name `url`'s host, checked during the
  ## handshake, before any of the request is sent. Raises `DownloadRefused`;
  ## network errors propagate as they are.
  checkedRequest(url, maxBytes, deadlineMs)
  let x = openExchange("answer", url, httpMethod, body, headers, deadlineMs, caFile)
  defer: x.client.close()
  result.code = x.code
  result.status = x.status
  result.headers = x.headers
  if x.code >= 200 and x.code < 300:
    discard x.readBody(httpMethod, maxBytes, cut = false, sink = sink)
  else:
    result.bodyCut = x.readBody(httpMethod, MaxErrorTextBytes, cut = true, sink = nil)
  result.body = x.kept

proc refuseUnanswered(deadlineMs: int) {.noreturn.} =
  refuse(drTimeout, "no answer came within the deadline of " & $deadlineMs & " ms")

proc connectWithin(x: AsyncExchange, url: string) {.async.} =
  ## Connects `x`'s client to `url`'s host and port within the deadline, as
  ## `std/httpclient` would (`asyncnet.dial`, then TLS for `https`), and
  ## gives it the connection, which its request then uses. The client's
  ## context accepts only a certificate for the URL's host
  ## (`newAsyncDownloadClient`). A connection made
  ## only after the deadline is closed as soon as it is made.
  privateAccess(HttpClientBase)
  let u = parseUri(url)
  let isSsl = u.scheme.toLowerAscii() == "https"
  if u.scheme.toLowerAscii() notin ["http", "https"] or u.hostname.len == 0:
    return  # the client's request reports what is wrong with the URL
  when not defined(ssl):
    if isSsl:
      return  # the client's request reports that TLS is not available
  let portNumber = if u.port.len > 0: parseInt(u.port)  # checkedRequest checked it
                   elif isSsl: 443
                   else: 80
  let wait = int(x.remainingMs())
  if wait <= 0:
    refuseUnanswered(x.deadlineMs)
  let dialing = asyncnet.dial(u.hostname, Port(portNumber))
  let connected = await dialing.withTimeout(wait)
  if not connected:
    dialing.addCallback(proc () =
      if not dialing.failed:
        try: dialing.read().close() except CatchableError: discard)
    refuseUnanswered(x.deadlineMs)
  let socket = dialing.read()
  x.client.socket = socket
  x.client.connected = true
  when defined(ssl):
    if isSsl:
      x.client.sslContext.wrapConnectedSocket(socket, handshakeAsClient, u.hostname)
  x.client.currentURL = u

proc boundedRequestAsync*(url: string, maxBytes: int64, httpMethod = HttpGet,
                          body = "", headers: HttpHeaders = nil,
                          deadlineMs = DefaultRequestDeadlineMs,
                          caFile = ""): Future[BoundedResponse] {.async.} =
  ## `boundedRequest` for a caller on the event loop, with the same rules and
  ## refusals, keeping the body in memory. Here `deadlineMs` also bounds
  ## everything before the body: connecting (to each of the host's addresses
  ## in turn), the TLS handshake and the head; an answer whose head has not
  ## come by then is refused (`drTimeout`). The connection is made before the
  ## request is handed to the client, so a request is never sent after its
  ## deadline: a connection that is made only after it is closed unused.
  ## Resolving the host's name is a blocking call that the deadline does not
  ## bound.
  checkedRequest(url, maxBytes, deadlineMs)
  let x = AsyncExchange(what: "answer", started: getMonoTime(), deadlineMs: deadlineMs)
  x.client = newAsyncDownloadClient(url, caFile)
  try:
    privateAccess(HttpClientBase)
    x.client.getBody = false
    await x.connectWithin(url)
    let left = int(x.remainingMs())
    if left <= 0:
      refuseUnanswered(deadlineMs)
    let call = x.client.request(url, httpMethod = httpMethod, body = body,
      headers = (if headers.isNil: newHttpHeaders() else: headers))
    if not await call.withTimeout(left):
      refuseUnanswered(deadlineMs)
    let resp = call.read()
    x.readHead(resp)
    result.code = x.code
    result.status = x.status
    result.headers = x.headers
    if x.code >= 200 and x.code < 300:
      discard await x.readBody(httpMethod, maxBytes, cut = false, sink = nil)
    else:
      result.bodyCut = await x.readBody(httpMethod, MaxErrorTextBytes, cut = true, sink = nil)
    result.body = x.kept
  finally:
    x.client.close()
