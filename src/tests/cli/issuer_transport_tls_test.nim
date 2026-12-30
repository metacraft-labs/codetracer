## src/tests/cli/issuer_transport_tls_test.nim
##
## The sign-in transport (`identity/http_transport`) over real TLS: it
## accepts an issuer only when the issuer's certificate chains to the CA file
## it was given AND names the issuer's host or address; a refused issuer
## never sees the request, so no sign-in or refresh token goes to it. Each
## case runs against a real TLS server on loopback (`tls_test_server.nim`)
## with certificates minted for the run.

import std/[asyncdispatch, net, strutils, unittest]
import nim_everywhere/http
import nim_everywhere/platform
import ../../ct/identity/http_transport
import tls_test_server

let pki = mintPki([
  ("good", "DNS:localhost,IP:127.0.0.1", false),
  ("wrong", "DNS:wrong.example", false),
  ("dnsip", "DNS:127.0.0.1", false),
  ("otherip", "IP:127.0.0.2", false),
  ("cnip", "CN:127.0.0.1", false)])

let good = startServer(pki, "good")
let wrong = startServer(pki, "wrong")
let dnsip = startServer(pki, "dnsip")
let otherip = startServer(pki, "otherip")
let cnip = startServer(pki, "cnip")

proc refresh(s: TlsServer; host: string): HttpResponse =
  ## A token refresh, the request that carries a credential, to `s` as `host`.
  s.connected()
  let transport = newIssuerHttpTransport(caFile = pki.ca, timeoutMs = 10_000)
  waitFor transport(newRequest(hmPost, "https://" & host & ":" & $s.port & "/token",
    "grant_type=refresh_token&refresh_token=r-1",
    @[HttpHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")]))

proc chainOnly(s: TlsServer): string =
  ## A connection that checks the chain and no name: every server answers it,
  ## so a refusal below is the name check, not a broken server.
  s.connected()
  try:
    let ctx = newContext(verifyMode = CVerifyPeer, caFile = pki.ca)
    let sock = net.dial("127.0.0.1", Port(s.port))
    try:
      ctx.wrapConnectedSocket(sock, handshakeAsClient, "")
      sock.send("GET / HTTP/1.1\r\nHost: check\r\nConnection: close\r\n\r\n")
      result = sock.recvLine(timeout = 10_000)
    finally:
      sock.close()
  except CatchableError as e:
    result = "refused: " & e.msg

template refusedUnseen(s: TlsServer; host: string) =
  let reply = refresh(s, host)
  check isTransportFailure(reply)
  if not isTransportFailure(reply):
    echo "  answer: ", reply.status, " ", reply.body
  let line = s.lastServed()
  check not sawRequest(line)
  if sawRequest(line):
    echo "  server log: ", line

suite "the sign-in transport checks the issuer's host name":
  test "every server answers a client that checks only the chain":
    for s in [good, wrong, dnsip, otherip, cnip]:
      check chainOnly(s).startsWith("HTTP/1.1 200")
      check sawRequest(s.lastServed())
  test "the right name":
    let reply = refresh(good, "localhost")
    check reply.status == 200
    check reply.body == "ok"
    check sawRequest(good.lastServed())
  test "the right address, matched as an address":
    let reply = refresh(good, "127.0.0.1")
    check reply.status == 200
    check sawRequest(good.lastServed())
  test "a trusted certificate for another name: refused, no token sent":
    refusedUnseen(wrong, "localhost")
  test "a DNS entry that spells the address does not match it: refused, no token sent":
    refusedUnseen(dnsip, "127.0.0.1")
  test "a certificate for another address: refused, no token sent":
    refusedUnseen(otherip, "127.0.0.1")
  test "a common name that spells the address does not match it: refused, no token sent":
    refusedUnseen(cnip, "127.0.0.1")
  test "one CA file, many requests: each is checked":
    for i in 1 .. 3:
      check refresh(good, "localhost").status == 200
      check sawRequest(good.lastServed())
      refusedUnseen(wrong, "localhost")

for s in [good, wrong, dnsip, otherip, cnip]:
  s.stop()
