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

import std/[httpclient, importutils, monotimes, net, os, strutils, times, uri]
when defined(posix):
  import std/posix
else:
  import std/tempfiles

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
    ## Raised by `streamDownload`. Nothing the sink was given is complete:
    ## the caller discards what it wrote.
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

proc refuse(refusal: DownloadRefusal, msg: string, status = 0) {.noreturn.} =
  let e = newException(DownloadRefused, msg)
  e.refusal = refusal
  e.status = status
  raise e

proc refusePastDeadline(deadlineMs: int) {.noreturn.} =
  refuse(drTimeout, "The download was still coming after its deadline of " &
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

proc statusCodeOf*(response: Response): int =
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
  ## missing. The caller removes the directory.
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

proc newDownloadClient*(timeoutMs = DownloadReadTimeoutMs): HttpClient =
  ## An HTTP client that follows no redirect and verifies TLS peers. It
  ## carries no credential of any other client.
  newHttpClient(maxRedirects = 0,
                sslContext = newContext(verifyMode = CVerifyPeer),
                timeout = timeoutMs)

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
  if deadlineMs < 1:
    refuse(drTimeout, "the download deadline is not positive")

  let started = getMonoTime()
  proc remainingMs(): int64 =
    deadlineMs.int64 - (getMonoTime() - started).inMilliseconds

  var client = newDownloadClient(min(DownloadReadTimeoutMs, deadlineMs))
  defer: client.close()
  privateAccess(HttpClientBase)
  client.getBody = false
  let resp = client.request(url, httpMethod = HttpGet,
                            headers = (if headers.isNil: newHttpHeaders() else: headers))
  # The status line is the server's: read its code here rather than through
  # `resp.code`, whose conversion rejects codes outside 0..599 with a Defect.
  let code = statusCodeOf(resp)
  if code == 0:
    refuse(drProtocol, "the server sent an invalid status line")
  if code >= 300 and code < 400:
    refuse(drRedirect, "Refusing to follow a redirect (HTTP " & $code &
      ") from the download URL: redirects are not followed.", code)
  if code < 200 or code >= 300:
    refuse(drStatus, "The download failed: HTTP " & $code & ".", code)

  var total = 0'i64
  proc readTimeout(): int =
    ## How long the next read may wait: the read timeout, cut to the time
    ## left before the deadline.
    let left = remainingMs()
    if left <= 0:
      refusePastDeadline(deadlineMs)
    int(min(left, DownloadReadTimeoutMs.int64))
  proc take(n: int64): string =
    ## Reads exactly `n` bytes (fewer only if the peer closes).
    let wait = readTimeout()
    try:
      client.socket.recv(int(n), wait)
    except TimeoutError as e:
      if remainingMs() <= 0:
        refusePastDeadline(deadlineMs)
      raise e
  proc takeLine(): string =
    let wait = readTimeout()
    try:
      client.socket.recvLine(wait)
    except TimeoutError as e:
      if remainingMs() <= 0:
        refusePastDeadline(deadlineMs)
      raise e
  proc deliver(data: string) =
    if total + data.len.int64 > maxBytes:
      refuse(drTooLarge, "The download is larger than its limit of " &
        $maxBytes & " bytes; nothing was kept.")
    total += data.len.int64
    sink(data)

  if seq[string](resp.headers.getOrDefault("Transfer-Encoding")).len > 1:
    refuse(drProtocol, "the server sent more than one Transfer-Encoding")
  let codingHeader: string = resp.headers.getOrDefault("Transfer-Encoding")
  let coding = codingHeader.strip().toLowerAscii()
  let lengthHeader: string = resp.headers.getOrDefault("Content-Length")
  if code == 204:
    return 0
  if coding.len > 0:
    if coding != "chunked":
      refuse(drProtocol, "unsupported Transfer-Encoding: " & coding.escape)
    while true:
      let size = parseChunkSize(takeLine())
      if size == 0:
        break
      if total + size > maxBytes:
        refuse(drTooLarge, "The download is larger than its limit of " &
          $maxBytes & " bytes; nothing was kept.")
      var left = size
      while left > 0:
        let part = take(min(left, DownloadChunkBytes.int64))
        if part.len == 0:
          refuse(drTruncated, "The download ended inside a chunk.")
        deliver(part)
        left -= part.len.int64
      if take(2) != "\r\n":
        refuse(drProtocol, "a chunk is not followed by CRLF")
  elif lengthHeader.len > 0:
    if seq[string](resp.headers.getOrDefault("Content-Length")).len > 1:
      refuse(drProtocol, "the server sent more than one Content-Length")
    let declared = parseDeclaredLength(lengthHeader)
    if declared > maxBytes:
      refuse(drTooLarge, "The download declares " & $declared &
        " bytes, more than its limit of " & $maxBytes & "; nothing was fetched.")
    var left = declared
    while left > 0:
      let part = take(min(left, DownloadChunkBytes.int64))
      if part.len == 0:
        refuse(drTruncated, "The download ended after " & $total & " of " &
          $declared & " bytes.")
      deliver(part)
      left -= part.len.int64
  else:
    # No length and no coding: the body ends when the server closes.
    while true:
      let part = take(DownloadChunkBytes)
      if part.len == 0:
        break
      deliver(part)
      if part.len < DownloadChunkBytes:
        break
  total
