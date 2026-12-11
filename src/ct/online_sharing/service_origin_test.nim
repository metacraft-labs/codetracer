## service_origin_test.nim
##
## The one rule for where CodeTracer sends credentials
## (`service_origin.chooseCredentialService`), where it reads the user's
## settings from (`remote_config.credentialServiceFor`), and the two commands
## whose tests need it directly:
##
## * the rule: the configured service (an origin, so another path on it is the
##   same server), a service the user allowed, a `ct download` confirmed for
##   one run, and the refusal of everything else, naming the origin and how to
##   allow it;
## * the allowlist is read from the user's own `remote.config` only — not
##   from one in the working directory (a checkout);
## * `ct login` (`authenticate.signIn`, with a stand-in for the browser) opens
##   a sign-in page only on the configured or an allowed service, and stores
##   the token that page hands back;
## * `ct ci` (`ci_service.resolveBaseUrl`) sends the CI token only to the
##   configured or an allowed service.
##
## The other commands are in `credential_destination_test.nim`.
##
## Lane: `mcr-enrichment-units` (discovered by `src/ct/online_sharing/*_test.nim`).

import std/[net, options, os, posix, strutils, unittest]
import service_origin, remote_config, authenticate, api_client
import ../ci/[ci_service, ci_api_client]
import test_support/fake_sharing_service

const
  Configured = "https://api.codetracer.com"
  AllowList = "/home/u/.config/codetracer/remote.config"
  StoredToken = "stored-sign-in-for-the-configured-service"

proc choose(requested: string, allowed: openArray[string] = [],
    confirmed = false, hint = ""): CredentialService =
  chooseCredentialService("ct upload", Configured, allowed, requested,
    AllowList, confirmed, hint)

suite "the rule: the configured service":
  test "no requested base is the configured service, as configured":
    let service = choose("")
    check service.ok
    check service.baseUrl == Configured
    check service.route == crConfigured
    check service.storedSignInMayGo

  test "the configured base written differently is the configured base":
    for written in ["HTTPS://API.codetracer.com:443/", " https://api.codetracer.com ",
                    "https://api.codetracer.com:0443"]:
      let service = choose(written)
      checkpoint written
      check service.ok
      check service.baseUrl == Configured
      check service.route == crConfigured

  test "another path on the configured origin reaches the same server":
    let service = choose("https://api.codetracer.com/tenant-a")
    check service.ok
    check service.baseUrl == "https://api.codetracer.com/tenant-a"
    check service.route == crConfigured
    check service.storedSignInMayGo

  test "a configured base that is not a plain URL is still the configured one":
    let service = chooseCredentialService("ct upload", "api.example.test", [],
      "", AllowList)
    check service.ok
    check service.baseUrl == "api.example.test"
    check service.route == crConfigured
    # Asked for by name, written exactly as configured, it is that service
    # too; written any other way it cannot be compared, so it is refused.
    const Literal = "http://[::1]:8080"
    let same = chooseCredentialService("ct upload", Literal, [], " " & Literal,
      AllowList)
    check same.ok
    check same.baseUrl == Literal
    check same.route == crConfigured
    let other = chooseCredentialService("ct upload", Literal, [],
      "http://[::1]:8081", AllowList)
    check not other.ok
    check "not a plain http(s)://host[:port] address" in other.error

suite "the rule: everything else is refused, naming it and how to allow it":
  test "another host is refused":
    let service = choose("https://other.example.test/api")
    check not service.ok
    check service.baseUrl.len == 0
    check not service.storedSignInMayGo
    check "ct upload" in service.error
    check Configured in service.error
    check "'https://other.example.test/api'" in service.error
    check (AllowedRemoteUrlsKey & "=https://other.example.test") in
      service.error
    check AllowList in service.error
    check "CODETRACER_REMOTE_BASE_URL" in service.error

  test "another scheme or port on the configured host is refused":
    for requested in ["http://api.codetracer.com",
                      "https://api.codetracer.com:8443"]:
      checkpoint requested
      check not choose(requested).ok

  test "a host that only starts or ends like the configured one is refused":
    for requested in ["https://api.codetracer.com.other.test",
                      "https://evilapi.codetracer.com",
                      "https://xapi.codetracer.com"]:
      checkpoint requested
      check not choose(requested).ok

  test "a base with user information, a query or another scheme is refused":
    for requested in ["https://user@api.codetracer.com",
                      "https://api.codetracer.com/?x=1",
                      "ftp://api.codetracer.com",
                      "api.codetracer.com"]:
      let service = choose(requested)
      checkpoint requested & ": " & service.error
      check not service.ok
      check "not a plain http(s)://host[:port] address" in service.error

suite "the rule: a service the user allowed":
  test "a base on an allowed origin is used, with the stored sign-in":
    let service = choose("https://ct.partner.example.test/api",
      ["https://ct.partner.example.test"])
    check service.ok
    check service.baseUrl == "https://ct.partner.example.test/api"
    check service.route == crAllowed
    check service.storedSignInMayGo

  test "an allowed entry is compared by origin, whatever its path or spelling":
    check choose("https://ct.partner.example.test",
      ["HTTPS://CT.Partner.example.test:443/some/path/"]).route == crAllowed

  test "an allowed origin allows only itself":
    let allowed = ["https://ct.partner.example.test"]
    for requested in ["http://ct.partner.example.test",
                      "https://ct.partner.example.test:8443",
                      "https://ct.partner.example.test.other.test",
                      "https://other.example.test"]:
      checkpoint requested
      check not choose(requested, allowed).ok

  test "an entry that is not a plain URL allows nothing":
    for entry in ["ct.partner.example.test", "*", "https://*.example.test", ""]:
      checkpoint entry
      check not choose("https://ct.partner.example.test", [entry]).ok

suite "the rule: a ct download confirmed for one run":
  const Hint = " To download from it this once, add --confirm-base-url."

  test "the confirmation accepts another service, without the stored sign-in":
    let service = choose("https://other.example.test", confirmed = true,
      hint = Hint)
    check service.ok
    check service.baseUrl == "https://other.example.test"
    check service.route == crConfirmedOnce
    check not service.storedSignInMayGo

  test "without it, the refusal says how to confirm":
    let service = choose("https://other.example.test", hint = Hint)
    check not service.ok
    check service.error.endsWith(Hint)

  test "an allowed service needs no confirmation and keeps the stored sign-in":
    let service = choose("https://other.example.test",
      ["https://other.example.test"], confirmed = true)
    check service.route == crAllowed
    check service.storedSignInMayGo

suite "the user's own remote.config is where services are allowed":
  let userConfig = initRemoteConfig()
  putEnv("CODETRACER_REMOTE_BASE_URL", "https://configured.example.test")

  test "the key may be repeated, and its entries are split on commas and spaces":
    createDir(userConfig.configDir)
    writeFile(userConfig.configFilePath,
      "CodeTracer-Remote-BearerToken=t\n" &
      AllowedRemoteUrlsKey & "=https://a.example.test, https://b.example.test\n" &
      "# " & AllowedRemoteUrlsKey & "=https://commented.example.test\n" &
      AllowedRemoteUrlsKey.toLowerAscii & "=https://c.example.test\thttps://d.example.test\n")
    check userConfig.allowedRemoteUrls() == @["https://a.example.test",
      "https://b.example.test", "https://c.example.test",
      "https://d.example.test"]
    check userConfig.readConfigValue(AllowedRemoteUrlsKey) ==
      "https://a.example.test, https://b.example.test"

  test "the configured service and the allowed ones come from the user's settings":
    check userConfig.credentialServiceFor("ct upload").baseUrl ==
      "https://configured.example.test"
    check userConfig.credentialServiceFor("ct upload",
      "https://c.example.test").route == crAllowed
    let refused = userConfig.credentialServiceFor("ct upload",
      "https://e.example.test")
    check not refused.ok
    check userConfig.configFilePath in refused.error
    expect ValueError:
      discard userConfig.credentialBaseUrl("ct upload", "https://e.example.test")

  test "a remote.config in the working directory allows nothing":
    let checkout = getTempDir() / "service-origin-checkout"
    createDir(checkout)
    writeFile(checkout / "remote.config",
      AllowedRemoteUrlsKey & "=https://planted.example.test\n")
    let before = getCurrentDir()
    setCurrentDir(checkout)
    try:
      check not initRemoteConfig().credentialServiceFor("ct upload",
        "https://planted.example.test").ok
    finally:
      setCurrentDir(before)

  delEnv("CODETRACER_REMOTE_BASE_URL")
  removeFile(userConfig.configFilePath)

suite "ct login and ct ci follow the rule":
  var configured = startFakeSharingService("payload")
  var allowed = startFakeSharingService("payload")
  var other = startFakeSharingService("payload")
  putEnv("CODETRACER_REMOTE_BASE_URL", configured.baseUrl)
  let userConfig = initRemoteConfig()
  userConfig.saveConfigValue(BearerTokenKey, StoredToken)
  userConfig.saveConfigValue(AllowedRemoteUrlsKey, allowed.baseUrl)

  # The stand-in for the browser: it records the page it was asked to open,
  # and answers the way the service's page does, by calling the loopback
  # address with a token.
  var pagesOpened: seq[string]
  var browser: Socket
  proc browserHanding(token: string): BrowserOpener =
    result = proc (url: string) =
      pagesOpened.add url
      let port = parseInt(url.split("desktop-port=")[1])
      browser = newSocket()
      browser.connect("127.0.0.1", Port(port))
      browser.send("GET /?desktop-cli-token=" & token &
        " HTTP/1.1\c\LHost: 127.0.0.1\c\L\c\L")
      # The request is complete: say so, so the flow's read of it ends here
      # rather than waiting for more, and still read its answer.
      discard posix.shutdown(browser.getFd(), SHUT_WR)
  proc browserWasSentTo(): string =
    ## Where the flow sent the browser once the token arrived.
    result = browser.recv(4096, timeout = 5_000)
    browser.close()

  setup:
    pagesOpened = @[]
    configured.clearRequests()
    allowed.clearRequests()
    other.clearRequests()
    userConfig.saveConfigValue(BearerTokenKey, StoredToken)

  test "ct login: another service is refused before any page is opened":
    var refusal = ""
    try:
      discard userConfig.signIn(other.baseUrl,
        browserHanding("token-from-the-other-service"))
    except ValueError as e:
      refusal = e.msg
    check other.baseUrl in refusal
    check (AllowedRemoteUrlsKey & "=" & other.baseUrl) in refusal
    check pagesOpened.len == 0
    check userConfig.readConfigValue(BearerTokenKey) == StoredToken

  test "ct login: the configured service's page is opened and its token stored":
    let signedIn = userConfig.signIn("",
      browserHanding("token-from-the-configured-service"))
    check signedIn == configured.baseUrl
    check pagesOpened.len == 1
    check pagesOpened[0].startsWith(configured.baseUrl &
      "/auth/desktop?desktop-port=")
    check (configured.baseUrl & "/auth/desktop/result?status=success") in
      browserWasSentTo()
    check userConfig.readConfigValue(BearerTokenKey) ==
      "token-from-the-configured-service"

  test "ct login: an allowed service's page is opened":
    let signedIn = userConfig.signIn(allowed.baseUrl,
      browserHanding("token-from-the-allowed-service"))
    check signedIn == allowed.baseUrl
    check pagesOpened.len == 1
    check pagesOpened[0].startsWith(allowed.baseUrl & "/auth/desktop?")
    discard browserWasSentTo()
    check userConfig.readConfigValue(BearerTokenKey) ==
      "token-from-the-allowed-service"

  test "ct ci: another service is refused before any request":
    for token in [none(string), some("explicit-ci-token")]:
      var refusal = ""
      try:
        var client = initApiClient(resolveBaseUrl(some(other.baseUrl)))
        discard client.getRunStatus(resolveToken(token), "run-1")
        client.close()
      except ValueError as e:
        refusal = e.msg
      check "ct ci" in refusal
      check (AllowedRemoteUrlsKey & "=" & other.baseUrl) in refusal
    check other.requests.len == 0

  test "ct ci: the configured service receives the run's requests":
    var client = initApiClient(resolveBaseUrl(none(string)))
    let status = client.getRunStatus(resolveToken(none(string)), "run-1")
    client.close()
    check status.status == "running"
    check configured.requestsCarrying(StoredToken).len == 1

  test "ct ci: an allowed service receives them":
    var client = initApiClient(resolveBaseUrl(some(allowed.baseUrl)))
    discard client.getRunStatus(resolveToken(none(string)), "run-1")
    client.close()
    check allowed.requestsCarrying(StoredToken).len == 1
    check configured.requests.len == 0

  delEnv("CODETRACER_REMOTE_BASE_URL")
  configured.stop()
  allowed.stop()
  other.stop()
