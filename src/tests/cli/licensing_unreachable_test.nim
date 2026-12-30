## `ct login` and `ct activate` when the sign-in service or the licensing
## server cannot be used: one sentence with the address and what to do, never
## a traceback, and never an offer to go on without checking a certificate.
##
## Real sockets for each case: a loopback port nobody listens on, a name that
## does not exist, a TLS server whose certificate the client does not trust
## (`tls_test_server.nim`), and a listener that accepts and never answers.

import std/[asyncdispatch, monotimes, net, os, strutils, times, unittest]
import ../../ct/identity/[http_transport, licensing_session]
import ../../ct/online_sharing/[licensing_activate, remote_config]
import tls_test_server

const LimitMs = 1_500

let pki = mintPki([("good", "DNS:localhost,IP:127.0.0.1", false)])
let untrusted = startServer(pki, "good")   # its CA is not given to the client

let silent = newSocket()
silent.bindAddr(Port(0), "127.0.0.1")
silent.listen()

proc closedPort(): int =
  let s = newSocket()
  s.bindAddr(Port(0), "127.0.0.1")
  result = int(s.getLocalAddr()[1])
  s.close()

type Fault = tuple[name, address, says: string]
let faults: seq[Fault] = @[
  ("refused", "http://127.0.0.1:" & $closedPort(), "connection refused"),
  ("no such name", "https://licensing.invalid", "was not found"),
  ("untrusted certificate", "https://localhost:" & $untrusted.port,
   "certificate was not accepted"),
  ("no answer", "http://127.0.0.1:" & $int(silent.getLocalAddr()[1]),
   "did not answer within 2 seconds")]

let scratch = getTempDir() / ("ct-licensing-unreachable-" & $getCurrentProcessId())
var counter = 0

proc config(issuer, server: string; accessExpires: string): RemoteConfig =
  ## A signed-in customer's file.
  inc counter
  createDir(scratch / $counter)
  result = initRemoteConfig(scratch / $counter / "remote.config")
  result.saveLicensingSettings(LicensingSettings(issuer: issuer, clientId: "c",
    audience: "391", serverUrl: server))
  result.saveConfigValues({"CodeTracer-Licensing-Refresh-Token": "RT-PLANTED",
    "CodeTracer-Licensing-Access-Token": "AT-PLANTED",
    "CodeTracer-Licensing-Access-Expires-At": accessExpires})

proc held(answer: string; stagedOnly: bool): InstallRun =
  InstallRun(exitCode: 0, output: """{"outcome":"kept","in_force":{"tier":"pro",
    "email":"fictional.buyer@example.com","expires_at":1830297600},"staged":[],"refused":[]}""")

template plain(said: string; fault: Fault) =
  check said.contains(fault.address)
  check said.contains(fault.says)
  check '\n' notin said
  for word in ["raceback", ".nim", "Exception", "RT-PLANTED", "AT-PLANTED",
               "insecure", "anyway", "skip"]:
    check word notin said

suite "a service that cannot be used":
  for fault in faults:
    test "ct login, sign-in service: " & fault.name:
      let rc = initRemoteConfig(scratch / "login-" & fault.name / "remote.config")
      let started = getMonoTime()
      let said = waitFor rc.deviceLogin(
        LicensingSettings(issuer: fault.address, clientId: "c", audience: "391",
                          serverUrl: "https://licensing.invalid"),
        newIssuerHttpTransport(timeoutMs = LimitMs), proc(): int64 = 1_000,
        proc(s: int): Future[void] = sleepAsync(0), proc(line: string) = discard)
      plain(said, fault)
      check not rc.hasLicensingSession
      check (getMonoTime() - started).inSeconds < 30

    test "ct activate, sign-in service: " & fault.name:
      let rc = config(fault.address, "https://licensing.invalid", "0")
      let r = waitFor activateFromLicensingServer(rc,
        newIssuerHttpTransport(timeoutMs = LimitMs), held, 5_000)
      plain(r.lines[0], fault)
      check r.lines[0].contains("Your current licence is kept")
      check r.lines[1].contains("valid until 2028-01-01")
      check r.exitCode == ActivateExitFailed
      check not rc.licensingSessionLapsed

    test "ct activate, licensing server: " & fault.name:
      let rc = config("https://issuer.invalid", fault.address, "9000")
      let r = waitFor activateFromLicensingServer(rc,
        newIssuerHttpTransport(timeoutMs = LimitMs), held, 5_000)
      plain(r.lines[0], fault)
      check r.lines[0].contains("Your current licence is kept")
      check r.lines[1].contains("valid until 2028-01-01")
      check r.exitCode == ActivateExitFailed

  test "a missing CA list is this computer's fault, not the server's":
    for error in ["No SSL/TLS CA certificates found.",
                  "Failed to load SSL/TLS CA certificate(s)."]:
      let said = failureSentence("https://a.test/x", error, 1_000)
      check said.startsWith("https://a.test was not contacted")
      check "did not prove" notin said

  test "of any other failure only the first line is shown":
    check failureSentence("https://a.test:8/x?y=z",
      "odd\nAsync traceback:\n  /src/remote.nim(62) licensingLogin", 1_000) ==
      "https://a.test:8 could not be reached: odd"

silent.close()
untrusted.stop()
removeDir(scratch)
