## test_agent_harbor_tls_name.nim -- CodeTracer's Agent Harbor source speaks
## only to a server whose certificate names the host of the configured URL.
##
## What runs is what a window runs: `newAgentHarborSource`
## (`headless_app/agent_harbor_host`), its live source and that source's
## workers and event stream (nim-agents-isonim-viewmodels `live_source`), over
## the native client of nim-agent-harbor. The window's loop is the test's calls
## of `tick`. Nothing on that path takes a certificate authority, so the test's
## own one is made the system's: the suite runs in a user and mount namespace
## of its own (`unshare`) whose `/etc/ssl/certs` holds only that authority.
## The host's store is neither read nor changed.
##
## THE SERVER is a real TLS server on loopback, in a thread, with a
## certificate minted for this run by the real `openssl` command. It answers a
## session list and records what arrived after the handshake, so "no key was
## sent" is read at the server.
##
## CASES: std/httpclient's asynchronous client reaches the server with the
## other name (the guard: the authority is trusted here, and a refusal is
## about the name); the source sends that server nothing and shows its list
## unavailable; and the source reaches the server with the right name, which
## receives the key and whose sessions are listed.
##
## Built with `-d:ssl -d:useOpenssl3` (its lane's flags). Linux only: other
## systems have no such namespace.

import std/[asyncdispatch, atomics, httpclient, monotimes, net, os, osproc, sequtils,
            strutils, sysrand, tempfiles, times, unittest]
from std/posix import exitnow
import nim_agents_isonim_viewmodels
import ../../../headless_app/agent_harbor_host

when not defined(ssl):
  {.error: "test_agent_harbor_tls_name needs -d:ssl".}

type
  Seen = object
    connections, handshakes: Atomic[int]
    stopping: Atomic[bool]
    requests: Channel[string]
  ServerArgs = tuple[listener: Socket; cert, key: string; seen: ptr Seen]
  Server = ref object
    listener: Socket
    port: int
    seen: ptr Seen
    thread: Thread[ServerArgs]

const SessionList = """{"items":[{"id":"s-1","status":"running",""" &
  """"task":{"prompt":"A session"},"createdAt":"2026-12-01T08:00:00Z",""" &
  """"updatedAt":"2026-12-01T08:00:00Z"}],"total":1,"nextPage":null}"""

proc serve(args: ServerArgs) {.thread.} =
  let tls = newContext(verifyMode = CVerifyNone, certFile = args.cert, keyFile = args.key)
  while true:
    var peer: Socket
    args.listener.accept(peer)
    if args.seen.stopping.load:
      peer.close()
      break
    args.seen.connections.atomicInc
    try:
      tls.wrapConnectedSocket(peer, handshakeAsServer)
      args.seen.handshakes.atomicInc
      var head = ""
      while not head.endsWith("\r\n\r\n"):
        let got = peer.recv(1, timeout = 5000)
        if got.len == 0: break
        head.add got
      args.seen.requests.send(head)
      let listed = head.startsWith("GET /api/v1/sessions?") or
        head.startsWith("GET /api/v1/sessions ")
      let body = if listed: SessionList else: """{"status":404,"detail":"no such route"}"""
      peer.send("HTTP/1.1 " & (if listed: "200 OK" else: "404 Not Found") &
        "\r\nContent-Type: application/json\r\nContent-Length: " & $body.len &
        "\r\nConnection: close\r\n\r\n" & body, flags = {})
    except CatchableError:
      discard  # the client refused the certificate, or left
    try: peer.close() except CatchableError: discard
  tls.destroyContext()

proc startServer(dir, name: string): Server =
  result = Server(listener: newSocket(), seen: createShared(Seen))
  result.seen.requests.open()
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.port = int(result.listener.getLocalAddr()[1])
  createThread(result.thread, serve, (result.listener, dir / (name & ".pem"),
    dir / (name & ".key"), result.seen))

proc stop(s: Server): seq[string] =
  ## Ends the server and returns every request it received.
  s.seen.stopping.store(true)
  let poke = newSocket()
  try: poke.connect("127.0.0.1", Port(s.port)) except CatchableError: discard
  poke.close()
  joinThread(s.thread)
  s.listener.close()
  while true:
    let (some, request) = s.seen.requests.tryRecv()
    if not some: break
    result.add request

type Shown = object
  state: AsyncState
  error: string
  listed: seq[string]

proc follow(port: int; key: string): Shown =
  ## A window's source over the server on `port`, ticked until its session
  ## list is there or was refused, and half a second longer, in which its
  ## event stream connects too.
  let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
    baseUrl: "https://127.0.0.1:" & $port, apiKey: key, origin: soConfiguration))
  let deadline = getMonoTime() + initDuration(seconds = 20)
  while source.strip.state.val == asLoading and getMonoTime() < deadline:
    discard source.tick()
    sleep(10)
  let settled = getMonoTime() + initDuration(milliseconds = 500)
  while getMonoTime() < settled:
    discard source.tick()
    sleep(10)
  result = Shown(state: source.strip.state.val, error: source.strip.error.val,
    listed: source.strip.listedSessions.mapIt(it.id))
  source.close()

proc newKey(): string =
  for b in urandom(16): result.add toHex(int(b), 2)

var casesRun = 0

proc cases(dir: string) =
  suite "an Agent Harbor server's certificate":
    test "guard: std's own asynchronous client reaches the other name's server":
      inc casesRun
      let server = startServer(dir, "other")
      let http = newAsyncHttpClient()
      let answer = waitFor http.request("https://127.0.0.1:" & $server.port & "/x")
      check answer.code == Http404
      http.close()
      check server.stop().len == 1

    test "a server whose certificate names another host receives nothing":
      inc casesRun
      let server = startServer(dir, "other")
      let key = newKey()
      let shown = follow(server.port, key)
      let received = server.stop()
      check server.seen.connections.load > 0
      check server.seen.handshakes.load == 0
      check received.len == 0
      check key notin received.join("\n")
      check shown.state == asError
      check shown.listed.len == 0
      check key notin shown.error

    test "the server the URL names receives the key, and its sessions are listed":
      inc casesRun
      let server = startServer(dir, "right")
      let key = newKey()
      let shown = follow(server.port, key)
      let received = server.stop()
      check shown.error == ""
      check shown.state == asReady
      check shown.listed == @["s-1"]
      check received.anyIt(("ApiKey " & key) in it)

proc findOpenssl(): string =
  ## `OPENSSL_BIN`, else `openssl` on PATH.
  result = getEnv("OPENSSL_BIN")
  if result.len == 0 or not fileExists(result): result = findExe("openssl")

proc run(cmd: seq[string]) =
  let (o, code) = execCmdEx(quoteShellCommand(cmd))
  doAssert code == 0, cmd.join(" ") & "\n" & o

proc mint(dir: string) =
  ## An authority and two server certificates it signs, for this run only.
  let openssl = findOpenssl()
  doAssert openssl.len > 0, "openssl not found: set OPENSSL_BIN"
  run(@[openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
        "-subj", "/CN=ct agent harbor test CA", "-keyout", dir / "ca.key",
        "-out", dir / "ca.pem"])
  for (name, san) in [("right", "IP:127.0.0.1"), ("other", "DNS:other.example.test")]:
    writeFile(dir / (name & ".ext"), "subjectAltName=" & san & "\n")
    run(@[openssl, "req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" & name,
          "-keyout", dir / (name & ".key"), "-out", dir / (name & ".csr")])
    run(@[openssl, "x509", "-req", "-in", dir / (name & ".csr"), "-CA", dir / "ca.pem",
          "-CAkey", dir / "ca.key", "-CAcreateserial", "-days", "2",
          "-extfile", dir / (name & ".ext"), "-out", dir / (name & ".pem")])

const DirVariable = "CT_HARBOR_TLS_TEST_DIR"
  ## Set for the child in the namespace: the folder with the certificates. Not
  ## an argument: `unittest` takes those for the names of the tests to run.

when isMainModule:
  if existsEnv(DirVariable):
    cases(getEnv(DirVariable))
    doAssert casesRun == 3, "ran " & $casesRun & " cases of 3"
    # A closed source does not wait for a worker's blocking read, so one may
    # still be inside OpenSSL here: end without the exit handlers, which would
    # free OpenSSL's state under it. What they would remove, this program's
    # temporary folders, is inside `dir` (`TMPDIR`), which the parent removes.
    flushFile(stdout)
    exitnow(cint(programResult))
  else:
    let unshare = findExe("unshare")
    doAssert unshare.len > 0, "the suite needs `unshare` (util-linux) on PATH"
    let dir = createTempDir("ct-harbor-tls-", "")
    var code = 1
    try:
      mint(dir)
      let child = startProcess(unshare, args = ["--user", "--map-root-user", "--mount",
        "--", "/bin/sh", "-c", "set -e\nmount -t tmpfs tmpfs /etc/ssl/certs\n" &
        "cp \"$1\"/ca.pem /etc/ssl/certs/ca-certificates.crt\n" &
        "exec env TMPDIR=\"$1\" " & DirVariable & "=\"$1\" \"$0\"", getAppFilename(), dir],
        options = {poParentStreams})
      code = child.waitForExit()
      child.close()
    finally:
      removeDir(dir)
    quit(code)
