## host_session_guard_test.nim
##
## The pieces of `ct host`'s admission rule (`index/host_session_guard.nim`)
## that the end-to-end suite
## (`src/tests/ct_host/test_ct_host_socket_requires_session_secret_and_origin.nim`)
## cannot reach from outside one run: a supervisor's secret (accepted, removed
## from the environment, never printed, refused when weak without being
## quoted), the origin lists for each kind of bind address,
## `CODETRACER_HOST_ALLOWED_ORIGINS`, and the host of the printed URL for each
## kind of bind address (the end-to-end suite binds loopback only).
##
## What is real: the module's own code under node, with node's `crypto`, `os`
## and `URL`. Requests are plain objects with the two fields the guard reads
## (`headers`, `url`), the shape node's `http.IncomingMessage` has; the
## end-to-end suite sends real ones. Two cases replace `os.hostname` while
## they run, to pin the host name a wildcard bind prints: one with capitals,
## and ones that are no URL host.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`).

import std/[unittest, jsffi, strutils]
import ../../common/assertion_tally

import ../index/host_session_guard

# One line: `ci/lib/run-nim-test-lane.sh` reads this spelling as the runtime
# assertion count.
const ExpectedAssertions = 69

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc setEnv(key, value: cstring) {.importjs: "process.env[#] = #".}
proc unsetEnv(key: cstring) {.importjs: "(delete process.env[#])".}
proc envIsSet(key: cstring): bool {.importjs: "(process.env[#] !== undefined)".}
proc fakeRequest(url: cstring; headers: JsObject): JsObject {.importjs:
  "({ url: #, headers: # })".}
# Node's `os.hostname` answers `name` until `restoreHostName` puts back the
# function this returns. The guard looks `os.hostname` up on every call, so
# it sees the replacement.
proc replaceHostName(name: cstring): JsObject {.importjs: """(function (name) {
  var os = require('os'), real = os.hostname;
  os.hostname = function () { return name; };
  return real;
})(#)""".}
proc restoreHostName(real: JsObject) {.importjs: "(require('os').hostname = #)".}

const Supplied = "supervisor-chosen-secret-0123456789-abcdefghij"

proc noHeaders(): JsObject = newJsObject()

proc headers(pairs: openArray[(string, string)]): JsObject =
  result = newJsObject()
  for (k, v) in pairs:
    result[k.cstring] = v.cstring

proc hostPart(url: string): string =
  ## The `<host>` of a printed `http://<host>:<port>[/?…]` URL, or "" when
  ## the URL has no such shape. The port follows the last `:` of the
  ## authority, so an IPv6 literal keeps its brackets and its colons.
  const scheme = "http://"
  if not url.startsWith(scheme):
    return ""
  let authority = url[scheme.len .. ^1].split('/')[0]
  let colon = authority.rfind(':')
  if colon <= 0: "" else: authority[0 ..< colon]

suite "ct host session secret":
  setup:
    unsetEnv(SessionSecretEnv.cstring)
    unsetEnv(AllowedOriginsEnv.cstring)

  test "a supplied secret is used, removed from the environment and not printed":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    let guard = newHostSessionGuard()
    ck guard.supplied
    ck not envIsSet(SessionSecretEnv.cstring)
    ck guard.secretMatches(Supplied)
    ck not guard.secretMatches(Supplied & "x")
    ck not guard.secretMatches("")
    ck guard.sessionUrl("127.0.0.1", 4000) == "http://127.0.0.1:4000"

  test "a generated secret is 256 bits of base64url, differs per run, and is printed":
    let a = newHostSessionGuard()
    let b = newHostSessionGuard()
    ck not a.supplied
    let url = a.sessionUrl("127.0.0.1", 4000)
    ck url.startsWith("http://127.0.0.1:4000/?" & SessionQueryParam & "=")
    let secret = url.split("=")[^1]
    ck secret.len == 43
    ck a.secretMatches(secret)
    ck not b.secretMatches(secret)

  test "a weak or malformed supplied secret is refused without quoting it":
    for bad in ["short", "x".repeat(MinSecretLen - 1),
                "has spaces and is long enough to pass length", "a".repeat(MaxSecretLen + 1)]:
      setEnv(SessionSecretEnv.cstring, bad.cstring)
      var message = ""
      try:
        discard newHostSessionGuard()
      except HostSessionError as e:
        message = e.msg
      ck message.len > 0
      ck bad notin message
      ck not envIsSet(SessionSecretEnv.cstring)

suite "ct host origins":
  setup:
    unsetEnv(SessionSecretEnv.cstring)
    unsetEnv(AllowedOriginsEnv.cstring)

  test "a loopback bind is reached as localhost, 127.0.0.1 and [::1]":
    let origins = pageOriginsFor("127.0.0.1", 4000)
    ck "http://127.0.0.1:4000" in origins
    ck "http://localhost:4000" in origins
    ck "http://[::1]:4000" in origins
    ck origins.len == 3

  test "another bind is reached at its own address only":
    ck pageOriginsFor("10.1.2.3", 4000) == @["http://10.1.2.3:4000"]

  test "a wildcard bind adds the interface addresses":
    let origins = pageOriginsFor("0.0.0.0", 4000)
    ck "http://127.0.0.1:4000" in origins
    ck "http://localhost:4000" in origins

  test "allowed origins are parsed as origins, and anything else is an error":
    ck parseAllowedOrigins("https://ci.example.com, http://Proxy.Example:8080/") ==
      @["https://ci.example.com", "http://proxy.example:8080"]
    for bad in ["ci.example.com", "https://ci.example.com/replay", "ftp://x.example",
                "https://user@ci.example.com", "https://ci.example.com/?a=1"]:
      expect HostSessionError:
        discard parseAllowedOrigins(bad)

  test "requests: the origin and the secret are both required":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    setEnv(AllowedOriginsEnv.cstring, "https://ci.example.com")
    let guard = newHostSessionGuard()
    # Before the page's port is known no page origin is accepted.
    ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied),
      headers({"origin": "http://127.0.0.1:4000"}))) == "origin not allowed"
    guard.setPagePort("127.0.0.1", 4000)
    let own = headers({"origin": "http://localhost:4000"})
    ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied), own)) == ""
    ck guard.refusal(fakeRequest(cstring"/", headers({
      "origin": "http://localhost:4000", SessionHeader: Supplied}))) == ""
    ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied),
      headers({"origin": "https://ci.example.com"}))) == ""
    # No Origin: a client that is not a browser page; the secret decides.
    ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied), noHeaders())) == ""
    ck guard.refusal(fakeRequest(cstring"/", own)) == "missing or wrong session secret"
    ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied & "&ct_session=" & Supplied),
      own)) == "missing or wrong session secret"
    for foreign in ["http://evil.example", "null", "http://localhost:4001",
                    "https://localhost:4000", "http://localhost:4000/"]:
      ck guard.refusal(fakeRequest(cstring("/?ct_session=" & Supplied),
        headers({"origin": foreign}))) == "origin not allowed"

# The `127.0.0.1` cases of the printed URL are in "ct host session secret"
# above. The cases here use a supplied secret, so the URL is exactly
# `http://<host>:<port>` and is compared whole; one generated-secret URL is
# checked by its start.
suite "ct host URL":
  setup:
    unsetEnv(SessionSecretEnv.cstring)
    unsetEnv(AllowedOriginsEnv.cstring)

  test "a bind address is the URL's host, in brackets when it is an IPv6 literal":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    let guard = newHostSessionGuard()
    ck guard.sessionUrl("::1", 4000) == "http://[::1]:4000"
    ck guard.sessionUrl("[::1]", 4000) == "http://[::1]:4000"
    ck guard.sessionUrl("fd00::7", 4000) == "http://[fd00::7]:4000"
    ck guard.sessionUrl("10.1.2.3", 4000) == "http://10.1.2.3:4000"
    # And a page opened at that URL passes the origin check.
    for bindAddress in ["::1", "fd00::7", "10.1.2.3"]:
      ck guard.sessionUrl(bindAddress, 4000) in pageOriginsFor(bindAddress, 4000)
    let generated = newHostSessionGuard()
    ck generated.sessionUrl("::1", 4000).startsWith(
      "http://[::1]:4000/?" & SessionQueryParam & "=")

  test "a wildcard bind is never the URL's host: no client can connect to it":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    let guard = newHostSessionGuard()
    for wildcard in ["0.0.0.0", "::", "[::]"]:
      let url = guard.sessionUrl(wildcard, 4000)
      ck hostPart(url) notin ["", "0.0.0.0", "::", "[::]"]
      ck url in pageOriginsFor(wildcard, 4000)

  test "a wildcard bind's URL names the machine's host name, as its page origins list it":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    let guard = newHostSessionGuard()
    let real = replaceHostName("CT-Host.Example")
    try:
      for wildcard in ["0.0.0.0", "::"]:
        ck guard.sessionUrl(wildcard, 4000) == "http://ct-host.example:4000"
        ck "http://ct-host.example:4000" in pageOriginsFor(wildcard, 4000)
    finally:
      restoreHostName(real)

  test "a host name that is no URL host gives way to the loopback address":
    setEnv(SessionSecretEnv.cstring, Supplied.cstring)
    let guard = newHostSessionGuard()
    for name in ["", "not a host name"]:
      let real = replaceHostName(name.cstring)
      try:
        for wildcard in ["0.0.0.0", "::"]:
          ck guard.sessionUrl(wildcard, 4000) == "http://127.0.0.1:4000"
          ck "http://127.0.0.1:4000" in pageOriginsFor(wildcard, 4000)
      finally:
        restoreHostName(real)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
