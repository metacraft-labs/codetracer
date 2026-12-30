## OAuth browser-based authentication flow.
##
## Replaces the C# ``AuthenticateModule``. The flow:
## 1. Start a TCP listener on localhost (ephemeral port).
## 2. Open the user's browser to the CI platform's auth page, passing the
##    callback port as a query parameter.
## 3. After the user authenticates, the CI platform redirects the browser
##    to ``http://127.0.0.1:{port}/?desktop-cli-token={token}``.
## 4. Extract the token from the HTTP GET request.
## 5. Save it to the remote config file.
## 6. Send a 302 redirect back to the CI platform's success page.
##
## Constants match ``AuthConstants.cs`` in the CI platform codebase:
## - ``DesktopPortQuery``  = ``"desktop-port"``
## - ``DesktopTokenQuery`` = ``"desktop-cli-token"``

import ../utilities/ct_output
import std/[browsers, net, os, strformat, strutils, uri]
import remote_config

const
  DesktopPortQuery = "desktop-port"
  DesktopTokenQuery = "desktop-cli-token"
  AuthDesktopPath = "/auth/desktop"
  AuthDesktopResultPath = "/auth/desktop/result"
  MaxHeaderBytes = 8192
  SpareConnectionMs = 2_000

proc extractQueryParam(httpRequest: string, paramName: string): string =
  ## Parses the first line of an HTTP request (``GET /?key=val&... HTTP/1.1``)
  ## and extracts the named query parameter value.
  let firstLine = httpRequest.split({'\r', '\n'})[0]
  # Expected format: "GET /?param1=val1&param2=val2 HTTP/1.1"
  let parts = firstLine.split(' ')
  if parts.len < 2:
    return ""
  let path = parts[1]
  let qPos = path.find('?')
  if qPos < 0:
    return ""
  let query = path[qPos + 1 .. ^1]
  for segment in query.split('&'):
    let eqPos = segment.find('=')
    if eqPos > 0:
      let key = segment[0 ..< eqPos]
      if key.cmpIgnoreCase(paramName) == 0:
        return decodeUrl(segment[eqPos + 1 .. ^1])
  return ""

proc authDesktopUrlFor*(baseRemoteAddress: string, port: int): string =
  ## The sign-in page `ct login` opens: ``{base}/auth/desktop?desktop-port=N``.
  let base = baseRemoteAddress.strip().strip(leading = false, chars = {'/'})
  fmt"{base}{AuthDesktopPath}?{DesktopPortQuery}={port}"

proc requestHead(client: Socket): string =
  ## The request line and the header lines, or "" for a connection that closes
  ## or says nothing: a browser opens spare ones. It ends at the blank line. The
  ## browser keeps the connection open until it has the answer, so a read that
  ## waits for a number of bytes never returns.
  try:
    while result.len < MaxHeaderBytes:
      let line = client.recvLine(timeout = SpareConnectionMs, maxLength = MaxHeaderBytes)
      if line.len == 0 or line == "\r\n": break
      result.add line & "\r\n"
  except TimeoutError, OSError: discard

proc sendResult(client: Socket, baseRemoteAddress, status: string) =
  ## Sends the browser on to the platform's page that says how it went.
  client.send("HTTP/1.1 302 Found\r\n" &
    "Location: " & baseRemoteAddress & AuthDesktopResultPath & "?status=" & status & "\r\n" &
    "Content-Length: 0\r\nConnection: close\r\n\r\n")

proc awaitToken*(server: Socket, remoteConfig: RemoteConfig, baseRemoteAddress: string) =
  ## Waits for the browser to come back to `server`, saves the token it brings
  ## and sends it on to the result page.
  var client: Socket
  var request = ""
  while request.len == 0:
    new(client)
    server.accept(client)
    request = client.requestHead()
    if request.len == 0: client.close()
  defer: client.close()

  let token = extractQueryParam(request, DesktopTokenQuery)
  if token.len == 0:
    client.sendResult(baseRemoteAddress, "error")
    raise newException(ValueError,
      "Authentication failed: no token received in browser callback.")
  remoteConfig.saveConfigValue(BearerTokenKey, token)
  client.sendResult(baseRemoteAddress, "success")

proc authenticate*(remoteConfig: RemoteConfig, baseRemoteAddress: string) =
  ## Runs the full browser-based OAuth flow.
  ## Blocks until the browser callback is received or the user cancels.
  let server = newSocket()
  defer: server.close()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(0), "127.0.0.1")
  server.listen()

  let port = server.getLocalAddr()[1].int

  # Build the auth URL that the browser will navigate to.
  let authUrl = authDesktopUrlFor(baseRemoteAddress, port)

  outputLine "Opening browser for authentication..."
  outputLine "If the browser does not open, navigate to:"
  outputLine "  " & authUrl

  try:
    openDefaultBrowser(authUrl)
  except CatchableError:
    # Non-fatal: the user can manually open the URL.
    discard

  server.awaitToken(remoteConfig, baseRemoteAddress)
  outputLine "Authentication successful. Token saved."
