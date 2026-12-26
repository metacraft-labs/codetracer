## src/tests/cli/tls_peer_name_test.nim
##
## A TLS client of `ct` accepts a server only when its certificate chains to
## a trusted CA AND names the host the client meant; the name is checked
## during the handshake, so a refused server never sees a request.
## `common/tls_peer_name` makes the contexts; `bounded_http` gives them to its
## blocking (`boundedRequest`) and asynchronous (`boundedRequestAsync`)
## clients. Each case runs against a real TLS server on loopback
## (`tls_test_server.nim`) with certificates minted for the run; the clients
## trust the test CA through their CA file.
##
## Cases:
## * every server is a working TLS server: a client that checks only the
##   chain, or one bound to the name the server's certificate carries, is
##   answered; so a refusal below is the name check, not a broken server;
## * the right name and the right address are accepted;
## * a trusted certificate for another name is refused, and the server saw
##   no request;
## * for an address, only a matching IP entry counts: a DNS entry that spells
##   the address, a subject common name that does, and an IP entry for
##   another address are each refused before the request;
## * one wildcard label matches, and only that: not the bare parent, not two
##   labels, not a partial label;
## * a CA that only the CA file names is not trusted without it, and a CA
##   nobody names is not trusted at all;
## * a connection given no host name of its own is decided by the context's
##   bound name alone, blocking and asynchronous;
## * one trailing dot of a name is the same name;
## * the per-connection form (`expectPeerName`), which needs a connection
##   that verifies its peer and whose context is not bound;
## * a context is bound once: not again by its owner, not after the thread
##   filled its contexts, not from another thread;
## * names that are refused outright, and the contexts: one per host and CA
##   file, kept for the thread's life up to `MaxBoundHosts` hosts and refused
##   beyond them, none for a URL that is not https, none that cannot check,
##   and none bound a second time.

import std/[asyncdispatch, asyncnet, net, strutils, unittest]
import ../../common/tls_peer_name
import ../../ct/utilities/bounded_http
import tls_test_server

let pki = mintPki([
  ("good", "DNS:localhost,IP:127.0.0.1", false),
  ("wrong", "DNS:wrong.example", false),
  ("wild", "DNS:*.example.test", false),
  ("partial", "DNS:a*.example.test", false),
  ("dnsip", "DNS:127.0.0.1", false),
  ("otherip", "IP:127.0.0.2", false),
  ("cnip", "CN:127.0.0.1", false),
  ("untrusted", "DNS:localhost,IP:127.0.0.1", true)])

type Ceiling = object
  kept, refusedOneMore, sameAfter, rebindRefused: bool

proc fillThread(arg: (string, ptr Ceiling)) {.thread.} =
  ## In a thread of its own (no context yet): `MaxBoundHosts` hosts get a
  ## context, one more is refused, and the first is still the same one.
  let (ca, outcome) = arg
  try:
    let first = hostBoundContext("h0.example.test", ca)
    for i in 1 ..< MaxBoundHosts:
      discard hostBoundContext("h" & $i & ".example.test", ca)
    outcome.kept = true
    try:
      discard hostBoundContext("one-more.example.test", ca)
    except PeerNameError:
      outcome.refusedOneMore = true
    outcome.sameAfter = hostBoundContext("h0.example.test", ca) == first
    try:
      bindPeerName(first, "other.example.test")
    except PeerNameError:
      outcome.rebindRefused = true
  except CatchableError as e:
    echo "  the thread stopped: ", e.msg

proc rebindThread(arg: (pointer, ptr bool)) {.thread.} =
  ## Another thread, given only the native context of one bound in the main
  ## thread, tries to bind it to another host.
  let (native, refused) = arg
  try:
    let ctx = SslContext()
    ctx.context = cast[typeof(ctx.context)](native)
    bindPeerName(ctx, "other.example.test")
  except PeerNameError:
    refused[] = true

var servers: seq[TlsServer]
proc server(leaf: string): TlsServer =
  result = startServer(pki, leaf)
  servers.add result

let good = server("good")
let wrong = server("wrong")
let wild = server("wild")
let partial = server("partial")
let dnsip = server("dnsip")
let otherip = server("otherip")
let cnip = server("cnip")
let untrusted = server("untrusted")

proc url(s: TlsServer; host: string): string =
  "https://" & host & ":" & $s.port & "/check"

proc syncGet(s: TlsServer; host: string; caFile = pki.ca): string =
  ## "200 ok" when the request was answered, else the refusal.
  s.connected()
  try:
    let r = boundedRequest(s.url(host), 1024, caFile = caFile)
    result = $r.code & " " & r.body
  except CatchableError as e:
    result = "refused: " & e.msg

proc asyncGet(s: TlsServer; host: string; caFile = pki.ca): string =
  s.connected()
  try:
    let r = waitFor boundedRequestAsync(s.url(host), 1024, caFile = caFile)
    result = $r.code & " " & r.body
  except CatchableError as e:
    result = "refused: " & e.msg

const RequestHead = "GET /check HTTP/1.1\r\nHost: check\r\nConnection: close\r\n\r\n"

proc bareSyncWith(s: TlsServer; ctx: SslContext): string =
  ## A blocking connection to `s` with `ctx`, given no host name of its own.
  s.connected()
  try:
    let sock = net.dial("127.0.0.1", Port(s.port))
    try:
      ctx.wrapConnectedSocket(sock, handshakeAsClient, "")
      sock.send(RequestHead)
      result = sock.recvLine(timeout = 10_000)
    finally:
      sock.close()
  except CatchableError as e:
    result = "refused: " & e.msg

proc bareSync(s: TlsServer; name: string; caFile = pki.ca): string =
  ## `bareSyncWith` the context bound to `name`: that context decides alone.
  bareSyncWith(s, hostBoundContext(name, caFile))

proc chainOnly(s: TlsServer; caFile = pki.ca): string =
  ## A connection that checks the chain and no name.
  bareSyncWith(s, newContext(verifyMode = CVerifyPeer, caFile = caFile))

proc bareAsync(s: TlsServer; name: string): string =
  proc go(ctx: SslContext): Future[string] {.async.} =
    let sock = await asyncnet.dial("127.0.0.1", Port(s.port))
    try:
      ctx.wrapConnectedSocket(sock, handshakeAsClient, "")
      await sock.send(RequestHead)
      return await sock.recvLine()
    finally:
      sock.close()
  let ctx = hostBoundContext(name, pki.ca)
  s.connected()
  try:
    result = waitFor go(ctx)
    if result.len == 0:
      result = "refused: no answer"
  except CatchableError as e:
    result = "refused: " & e.msg

proc perConnection(s: TlsServer; name: string; verify = CVerifyPeer; boundTo = ""): string =
  ## A connection whose own context checks no name (or is bound to `boundTo`),
  ## with `expectPeerName` set on it before the handshake.
  proc go(ctx: SslContext): Future[string] {.async.} =
    let sock = await asyncnet.dial("127.0.0.1", Port(s.port))
    try:
      ctx.wrapConnectedSocket(sock, handshakeAsClient, "")
      if not sock.expectPeerName(name):
        return "refused: the name could not be bound"
      await sock.send(RequestHead)
      return await sock.recvLine()
    finally:
      sock.close()
  let ctx = if boundTo.len > 0: hostBoundContext(boundTo, pki.ca)
            else: newContext(verifyMode = verify, caFile = pki.ca)
  s.connected()
  try:
    result = waitFor go(ctx)
    if result.len == 0:
      result = "refused: no answer"
  except CatchableError as e:
    result = "refused: " & e.msg

template accepted(s: TlsServer; attempt: string) =
  ## `attempt` is answered, and `s` logged its request.
  let a = attempt
  check a.startsWith("200 ok") or a.startsWith("HTTP/1.1 200")
  if not (a.startsWith("200 ok") or a.startsWith("HTTP/1.1 200")):
    echo "  answer: ", a
  check sawRequest(s.lastServed())

template refusedUnseen(s: TlsServer; attempt: string) =
  ## `attempt` is refused, and `s` logged its connection with no request.
  let a = attempt
  check a.startsWith("refused: ")
  if not a.startsWith("refused: "):
    echo "  answer: ", a
  let line = s.lastServed()
  check not sawRequest(line)
  if sawRequest(line):
    echo "  server log: ", line

suite "every server answers a client that accepts its certificate":
  test "a client that checks only the chain":
    for s in [good, wrong, wild, partial, dnsip, otherip, cnip]:
      accepted(s, chainOnly(s))
    accepted(untrusted, chainOnly(untrusted, caFile = pki.otherCa))
  test "a client bound to the name the certificate carries":
    accepted(wrong, bareSync(wrong, "wrong.example"))
    accepted(otherip, bareSync(otherip, "127.0.0.2"))
    accepted(untrusted, bareSync(untrusted, "localhost", caFile = pki.otherCa))

suite "a blocking TLS client accepts only a certificate that names its host":
  test "the right name":
    accepted(good, syncGet(good, "localhost"))
  test "the right address, matched as an address":
    accepted(good, syncGet(good, "127.0.0.1"))
  test "a trusted certificate for another name is refused before the request":
    refusedUnseen(wrong, syncGet(wrong, "localhost"))
  test "a DNS entry that spells the address does not match the address":
    refusedUnseen(dnsip, syncGet(dnsip, "127.0.0.1"))
  test "a common name that spells the address does not match the address":
    refusedUnseen(cnip, syncGet(cnip, "127.0.0.1"))
  test "a certificate for another address is refused before the request":
    refusedUnseen(otherip, syncGet(otherip, "127.0.0.1"))
  test "the test CA is trusted through the CA file only":
    refusedUnseen(good, syncGet(good, "localhost", caFile = ""))
  test "a CA nobody names is not trusted":
    refusedUnseen(untrusted, syncGet(untrusted, "localhost"))

suite "a blocking connection given no host name is decided by the bound name":
  test "the right name":
    accepted(good, bareSync(good, "localhost"))
  test "the right address":
    accepted(good, bareSync(good, "127.0.0.1"))
  test "another name is refused before the request":
    refusedUnseen(wrong, bareSync(wrong, "localhost"))
  test "another address is refused before the request":
    refusedUnseen(otherip, bareSync(otherip, "127.0.0.1"))
  test "a DNS entry that spells the address does not match the address":
    refusedUnseen(dnsip, bareSync(dnsip, "127.0.0.1"))
  test "a common name that spells the address does not match the address":
    refusedUnseen(cnip, bareSync(cnip, "127.0.0.1"))
  test "a wildcard matches one left-most label":
    accepted(wild, bareSync(wild, "a.example.test"))
  test "one trailing dot is the same name":
    accepted(wild, bareSync(wild, "b.example.test."))
    accepted(good, bareSync(good, "localhost."))
  test "a wildcard does not match the bare parent":
    refusedUnseen(wild, bareSync(wild, "example.test"))
  test "a wildcard does not match two labels":
    refusedUnseen(wild, bareSync(wild, "a.b.example.test"))
  test "a partial wildcard label matches nothing":
    refusedUnseen(partial, bareSync(partial, "ab.example.test"))

suite "an asynchronous TLS client accepts only a certificate that names its host":
  test "the right name":
    accepted(good, asyncGet(good, "localhost"))
  test "the right address, matched as an address":
    accepted(good, asyncGet(good, "127.0.0.1"))
  test "a trusted certificate for another name is refused before the request":
    refusedUnseen(wrong, asyncGet(wrong, "localhost"))
  test "a DNS entry that spells the address does not match the address":
    refusedUnseen(dnsip, asyncGet(dnsip, "127.0.0.1"))
  test "a common name that spells the address does not match the address":
    refusedUnseen(cnip, asyncGet(cnip, "127.0.0.1"))
  test "a certificate for another address is refused before the request":
    refusedUnseen(otherip, asyncGet(otherip, "127.0.0.1"))
  test "the test CA is trusted through the CA file only":
    refusedUnseen(good, asyncGet(good, "localhost", caFile = ""))
  test "a CA nobody names is not trusted":
    refusedUnseen(untrusted, asyncGet(untrusted, "localhost"))

suite "an asynchronous connection given no host name is decided by the bound name":
  test "the right name":
    accepted(good, bareAsync(good, "localhost"))
  test "another name is refused before the request":
    refusedUnseen(wrong, bareAsync(wrong, "localhost"))
  test "a common name that spells the address does not match the address":
    refusedUnseen(cnip, bareAsync(cnip, "127.0.0.1"))
  test "a wildcard matches one left-most label":
    accepted(wild, bareAsync(wild, "a.example.test"))
  test "a wildcard does not match two labels":
    refusedUnseen(wild, bareAsync(wild, "a.b.example.test"))
  test "a partial wildcard label matches nothing":
    refusedUnseen(partial, bareAsync(partial, "ab.example.test"))

suite "the name bound on one connection":
  test "the right name":
    accepted(good, perConnection(good, "localhost"))
  test "another name is refused before the request":
    refusedUnseen(wrong, perConnection(wrong, "localhost"))
  test "a DNS entry that spells the address does not match the address":
    refusedUnseen(dnsip, perConnection(dnsip, "127.0.0.1"))
  test "a connection that does not verify its peer gets no name":
    refusedUnseen(good, perConnection(good, "localhost", verify = CVerifyNone))
  test "a connection of a bound context takes no other name":
    refusedUnseen(wrong, perConnection(wrong, "wrong.example", boundTo = "localhost"))

suite "names that are refused outright":
  test "a name that starts with a dot":
    expect PeerNameError:
      discard hostBoundContext(".example.test", pki.ca)
  test "a name a resolver could read as an address":
    for name in ["127.1", "127.1.", "0x7f.1", "0x7f000001", "example.123", "1.2.3.4.5"]:
      expect PeerNameError:
        discard hostBoundContext(name, pki.ca)
  test "an address with a trailing dot, two trailing dots, the root alone":
    for name in ["127.0.0.1.", "[::1].", "example.test..", ".", "..", "a..example.test"]:
      expect PeerNameError:
        discard hostBoundContext(name, pki.ca)
  test "a character no host name has":
    for name in ["*.example.test", "a b.example.test", "a/b.example.test", "a@example.test"]:
      expect PeerNameError:
        discard hostBoundContext(name, pki.ca)
  test "an ordinary name and an address are not refused":
    discard hostBoundContext("a.example.test", pki.ca)
    discard hostBoundContext("x_y-1.example.test", pki.ca)
    discard hostBoundContext("10.0.0.1", pki.ca)
  test "a name with one trailing dot has the context of the name without it":
    check hostBoundContext("example.test.", pki.ca) == hostBoundContext("example.test", pki.ca)

suite "the contexts":
  test "one per host and CA file":
    let a = hostBoundContext("localhost", pki.ca)
    check hostBoundContext("localhost", pki.ca) == a
    check hostBoundContext("LOCALHOST", pki.ca) == a
    check hostBoundContext("127.0.0.1", pki.ca) != a
    check hostBoundContext("localhost", pki.otherCa) != a
    check hostBoundContext("localhost") != a
  test "an https URL gets its host's context, any other scheme none":
    check contextForUrl("https://localhost:1/x", pki.ca) == hostBoundContext("localhost", pki.ca)
    check contextForUrl("https://[::1]:1/x", pki.ca) == hostBoundContext("::1", pki.ca)
    check contextForUrl("http://127.0.0.1:1/x", pki.ca).isNil
  test "no context without a host":
    expect PeerNameError:
      discard hostBoundContext("", pki.ca)
  test "no name on a context that does not verify peers":
    expect PeerNameError:
      bindPeerName(newContext(verifyMode = CVerifyNone), "localhost")
  test "a context handed out is not bound a second time":
    expect PeerNameError:
      bindPeerName(hostBoundContext("localhost", pki.ca), "wrong.example")
  test "a context of the caller's own is bound once":
    let own = newContext(verifyMode = CVerifyPeer, caFile = pki.ca)
    bindPeerName(own, "localhost")
    expect PeerNameError:
      bindPeerName(own, "wrong.example")
    accepted(good, bareSyncWith(good, own))
    refusedUnseen(wrong, bareSyncWith(wrong, own))
  test "a context bound in one thread is not bound again from another":
    var refused = false
    var th: Thread[(pointer, ptr bool)]
    createThread(th, rebindThread, (cast[pointer](hostBoundContext("localhost", pki.ca).context), addr refused))
    joinThread(th)
    check refused
    accepted(good, bareSync(good, "localhost"))
  test "a thread keeps MaxBoundHosts contexts and refuses one more":
    var outcome: Ceiling
    var th: Thread[(string, ptr Ceiling)]
    createThread(th, fillThread, (pki.ca, addr outcome))
    joinThread(th)
    check outcome.kept
    check outcome.refusedOneMore
    check outcome.sameAfter
    check outcome.rebindRefused
  test "an address in brackets is the address":
    check peerName("[::1]") == "::1"
    check peerName("localhost") == "localhost"

for s in servers:
  s.stop()
