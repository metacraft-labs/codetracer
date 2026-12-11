## Test support for the ``ct ci`` suites (``bpf_monitor_test.nim``,
## ``bpf_monitor_native_test.nim``): environment variables a test sets and
## puts back, scratch directories, and a loopback HTTP server that stands in
## for the CI API.
##
## Both suites run under ``--mm:refc`` (``just test-bpf-monitor``,
## ``just test-bpf-native``); nothing here depends on the memory manager.

import std/[net, os, strutils]
from std/nativesockets import SocketHandle

# ---------------------------------------------------------------------------
# Helpers: environment variables and scratch directories
# ---------------------------------------------------------------------------

type SavedEnvVar* = tuple[varName: string, wasSet: bool, oldValue: string]
  ## One variable as ``withEnv`` found it.

template withEnv*(vars: openArray[(string, string)], body: untyped) =
  ## Runs ``body`` with each ``(name, value)`` set, or removed when the value
  ## is empty, then puts every variable back as it was (set or unset),
  ## whether ``body`` passed, failed or raised.
  var savedEnv: seq[SavedEnvVar]
  for (envName, envValue) in vars:
    savedEnv.add((envName, existsEnv(envName), getEnv(envName)))
    if envValue.len == 0: delEnv(envName) else: putEnv(envName, envValue)
  try:
    body
  finally:
    for saved in savedEnv:
      if saved.wasSet: putEnv(saved.varName, saved.oldValue)
      else: delEnv(saved.varName)

proc scratchRoot*(): string =
  ## This program's own scratch parent; each suite file removes it at its end.
  getTempDir() / ("ct-ci-tests-" & $getCurrentProcessId())

proc freshScratchDir*(name: string): string =
  ## A new, empty directory for one test.
  result = scratchRoot() / name
  removeDir(result)
  createDir(result)

# ---------------------------------------------------------------------------
# Helper: a loopback CI API server
# ---------------------------------------------------------------------------
# A minimal HTTP/1.1 server on 127.0.0.1 that records every request and
# answers the n-th one with the n-th canned status line. Nothing in it waits
# on time: ``startLoopback`` binds the listening socket before the server
# thread exists, so no connection can arrive too early; the thread records a
# request before answering it, so the record exists by the time the client
# call returns; and ``stopLoopback`` ends the thread with one last connection
# instead of a timeout. Every answer carries ``Connection: close``, so the
# client opens a new connection for its next request.

type
  CapturedRequest* = object
    ## One request as the loopback server received it.
    requestLine*: string                      ## e.g. "POST /api/v1/ci/runs HTTP/1.1"
    headers*: seq[tuple[name, value: string]]  ## names lower-cased
    body*: string

  LoopbackArg = tuple[listener: SocketHandle, statuses: seq[string]]

  LoopbackServer* = object
    ## Started by ``startLoopback``; always ``stopLoopback`` it in a ``finally``.
    listener: Socket
    port: Port
    worker: Thread[LoopbackArg]
    baseUrl*: string

const LoopbackStopLine = "STOP / HTTP/1.1"
  ## The request line ``stopLoopback`` sends to end the server thread.

var loopbackRequests: Channel[CapturedRequest]
  ## Requests recorded by the server thread, in arrival order.

# Opened once for the whole program and drained by every ``stopLoopback``:
# with ``--mm:refc`` a channel that has been closed cannot be opened again.
loopbackRequests.open()

proc headerValue*(request: CapturedRequest, name: string): string =
  ## The value of header ``name`` (in any letter case), or "" when absent.
  for header in request.headers:
    if cmpIgnoreCase(header.name, name) == 0:
      return header.value

proc answerOne(conn: Socket, status: string): bool =
  ## Reads one request from ``conn``, records it and answers it with
  ## ``status`` and an empty JSON object. Returns false for the stop request.
  let requestLine = conn.recvLine()
  if requestLine.len == 0 or requestLine == LoopbackStopLine:
    return false
  var request = CapturedRequest(requestLine: requestLine)
  var contentLength = 0
  while true:
    let line = conn.recvLine()
    if line.len == 0 or line == "\c\L":
      break
    let colon = line.find(':')
    if colon > 0:
      let name = line[0 ..< colon].strip().toLowerAscii()
      let value = line[colon + 1 .. ^1].strip()
      request.headers.add((name, value))
      if name == "content-length":
        contentLength = parseInt(value)
  if contentLength > 0:
    request.body = conn.recv(contentLength)
  loopbackRequests.send(request)
  const answerBody = "{}"
  conn.send("HTTP/1.1 " & status & "\c\L" &
    "Content-Type: application/json\c\L" &
    "Content-Length: " & $answerBody.len & "\c\L" &
    "Connection: close\c\L\c\L" & answerBody)
  true

proc serveLoopback(arg: LoopbackArg) {.thread.} =
  ## The server thread. It accepts on the listener ``startLoopback`` bound,
  ## which the main thread owns and closes, until the stop request arrives.
  {.cast(gcsafe).}:
    let listener = newSocket(arg.listener)
    var answered = 0
    while true:
      var conn: Socket
      try:
        listener.accept(conn)
      except CatchableError:
        break
      var keepServing = true
      try:
        keepServing = answerOne(conn,
          arg.statuses[min(answered, arg.statuses.high)])
      except CatchableError:
        discard  # the client sees the dropped connection and reports it
      finally:
        conn.close()
      if not keepServing:
        break
      inc answered

proc startLoopback*(server: var LoopbackServer, statuses: seq[string]) =
  ## Listens on an ephemeral 127.0.0.1 port and starts the thread that
  ## answers the n-th request with ``statuses[n]`` (the last one repeats).
  server.listener = newSocket()
  server.listener.setSockOpt(OptReuseAddr, true)
  server.listener.bindAddr(Port(0), "127.0.0.1")
  server.listener.listen()
  server.port = server.listener.getLocalAddr()[1]
  server.baseUrl = "http://127.0.0.1:" & $server.port
  createThread(server.worker, serveLoopback,
    (listener: server.listener.getFd(), statuses: statuses))

proc stopLoopback*(server: var LoopbackServer): seq[CapturedRequest] =
  ## Ends the server thread with the stop request, closes the listener and
  ## returns every request the server recorded, in arrival order.
  let poke = newSocket()
  try:
    poke.connect("127.0.0.1", server.port)
    poke.send(LoopbackStopLine & "\c\L\c\L")
  finally:
    poke.close()
  joinThread(server.worker)
  server.listener.close()
  while true:
    let (available, request) = loopbackRequests.tryRecv()
    if not available:
      break
    result.add(request)
