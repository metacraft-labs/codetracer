## The licensing session against a scripted issuer: what `ct login` sends and
## stores, when `ct activate` renews its access token, and that the refresh
## token appears in no line a person or a log can read.
##
## The transport is `nim_everywhere`'s fake, which records every request and
## replays scripted answers, as in `oidc_test.nim`: the assertions are about
## the bytes this code SENT and the file it WROTE. The real issuer is the
## demo's end-to-end run (CTSS-M1 test_client_activates_from_the_licensing_server).
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import std/[asyncdispatch, base64, json, os, osproc, strtabs, strutils, unittest, uri]
import ../../common/assertion_tally
import nim_everywhere/http
import nim_everywhere/[async_compat, platform]
import ../online_sharing/remote_config
import ./licensing_session
import ../utilities/[display_text, file_lock]

const ExpectedAssertions = 109
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

const
  Issuer = "https://issuer.test"
  ClientId = "codetracer-client-test"
  Audience = "391000000000000001"
  PlantedRefresh = "RT-PLANTED-7f3a9c"
  RotatedRefresh = "RT-ROTATED-51be02"

proc discoveryDoc(): string =
  $(%*{
    "issuer": Issuer,
    "jwks_uri": Issuer & "/oauth/v2/keys",
    "token_endpoint": Issuer & "/oauth/v2/token",
    "authorization_endpoint": Issuer & "/oauth/v2/authorize",
    "device_authorization_endpoint": Issuer & "/oauth/v2/device_authorization",
    "id_token_signing_alg_values_supported": ["RS256"]})

proc b64url(s: string): string =
  base64.encode(s, safe = true).strip(leading = false, chars = {'='})

proc idTokenFor(email: string): string =
  b64url($(%*{"alg": "RS256", "kid": "k1", "typ": "JWT"})) & "." &
    b64url($(%*{"iss": Issuer, "sub": "u1", "aud": [ClientId], "email": email,
                "exp": 4_000_000_000, "iat": 1})) & "." & b64url("sig")

proc tokenAnswer(access, refresh: string; expiresIn = 900): string =
  var doc = %*{"id_token": idTokenFor("fictional.buyer@example.com"),
               "access_token": access, "token_type": "Bearer",
               "expires_in": expiresIn}
  if refresh.len > 0: doc["refresh_token"] = %refresh
  $doc

proc settings(): LicensingSettings =
  LicensingSettings(issuer: Issuer, clientId: ClientId, audience: Audience,
                    serverUrl: "http://127.0.0.1:1")

var dirCounter = 0
proc freshConfig(): RemoteConfig =
  inc dirCounter
  let dir = getTempDir() / ("ct-licensing-session-test-" & $getCurrentProcessId() &
                            "-" & $dirCounter)
  createDir(dir)
  initRemoteConfig(dir / "remote.config")

proc configText(rc: RemoteConfig): string =
  if fileExists(rc.configFilePath): readFile(rc.configFilePath) else: ""

proc noSleep(seconds: int): Future[void] =
  result = newFuture[void]("noSleep")
  result.complete()

proc deviceAnswer(): string =
  $(%*{"device_code": "DEV-CODE-x", "user_code": "WDJB-MJHT",
       "verification_uri": Issuer & "/device",
       "verification_uri_complete": Issuer & "/device?user_code=WDJB-MJHT",
       "expires_in": 600, "interval": 5})

proc signedIn(rc: RemoteConfig; accessExpiresIn = 900): seq[string] =
  ## A completed device login with the planted refresh token; the lines shown.
  let fake = newFakeHttp(@[
    response(200, discoveryDoc()),
    response(200, deviceAnswer()),
    response(400, $(%*{"error": "authorization_pending"})),
    response(200, tokenAnswer("AT-1", PlantedRefresh, accessExpiresIn))])
  var lines: seq[string]
  let err = waitFor rc.deviceLogin(settings(), fake.asyncTransport(),
    proc(): int64 = 1_000, noSleep, proc(line: string) = lines.add line)
  doAssert err == "", err
  lines

const HolderEnv = "CT_LICENSING_SESSION_TEST_HOLDER"
const HolderServerEnv = "CT_LICENSING_SESSION_TEST_HOLDER_SERVER"
if getEnv(HolderEnv, "").len > 0:
  # The other `ct` of "a second ct waits": it holds the session, renews it and
  # stores what it got.
  let rc = initRemoteConfig(getEnv(HolderEnv))
  var lock = acquireFileLock(rc.configDir / SessionLockFileName, 1_000)
  doAssert lock.held
  writeFile(rc.configDir / "holding", "")
  sleep(700)
  rc.saveConfigValues({"CodeTracer-Licensing-Refresh-Token": RotatedRefresh,
                       "CodeTracer-Licensing-Access-Token": "AT-OTHER",
                       "CodeTracer-Licensing-Access-Expires-At": "9000",
                       LicensingServerUrlKey: getEnv(HolderServerEnv, "https://licensing.test")})
  lock.release()
  quit(0)

suite "ct login: the device grant for the licensing audience":
  test "the scopes ask for the user's organisation and the audience":
    # what every grant sends (the device and the refresh grant both use
    # `licensingScopes`; their request bodies are checked below): without the
    # organisation scope the licensing server refuses every token
    let scopes = licensingScopes(Audience).split(' ')
    ck "urn:zitadel:iam:user:resourceowner" in scopes
    ck ("urn:zitadel:iam:org:project:id:" & Audience & ":aud") in scopes

  test "an access token that names the user's organisation is told apart":
    proc jws(claims: string): string =
      base64.encode("""{"alg":"RS256","kid":"k"}""", safe = true).strip(
        leading = false, chars = {'='}) & "." &
        base64.encode(claims, safe = true).strip(leading = false, chars = {'='}) &
        ".c2ln"
    ck accessTokenNamesUserOrganisation(
      jws("""{"urn:zitadel:iam:user:resourceowner:id":"100000000000000001"}"""))
    ck not accessTokenNamesUserOrganisation(jws("""{"sub":"1"}"""))
    ck not accessTokenNamesUserOrganisation(
      jws("""{"urn:zitadel:iam:user:resourceowner:id":""}"""))
    ck not accessTokenNamesUserOrganisation("AT-opaque")

  test "the request asks for the project audience and carries no secret":
    let rc = freshConfig()
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(200, deviceAnswer()),
      response(200, tokenAnswer("AT-1", PlantedRefresh))])
    var lines: seq[string]
    let err = waitFor rc.deviceLogin(settings(), fake.asyncTransport(),
      proc(): int64 = 1_000, noSleep, proc(line: string) = lines.add line)
    ck err == ""
    let body = fake.requests[1].body
    ck body.contains("client_id=" & ClientId)
    ck body.contains(encodeUrl("urn:zitadel:iam:org:project:id:" & Audience & ":aud"))
    # the user's organisation, which the licensing server needs in the token
    ck body.contains(encodeUrl(" urn:zitadel:iam:user:resourceowner"))
    ck body.contains("offline_access")
    ck not body.contains("client_secret")

  test "the person sees the user code and the account, never a token":
    let rc = freshConfig()
    let lines = signedIn(rc)
    let shown = lines.join("\n")
    ck shown.contains("WDJB-MJHT")
    ck shown.contains("fictional.buyer@example.com")
    ck not shown.contains("DEV-CODE-x")
    ck not shown.contains(PlantedRefresh)
    ck not shown.contains("AT-1")

  test "the session and its settings are stored, owner-only":
    let rc = freshConfig()
    discard signedIn(rc)
    ck rc.hasLicensingSession
    ck rc.licensingEmail == "fictional.buyer@example.com"
    ck rc.loadLicensingSettings == settings()
    ck rc.configText.contains(PlantedRefresh)
    when defined(posix):
      ck getFilePermissions(rc.configFilePath) <= {fpUserRead, fpUserWrite}
    else:
      ck true

  test "an issuer that returns no refresh token is refused, nothing stored":
    let rc = freshConfig()
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(200, deviceAnswer()),
      response(200, tokenAnswer("AT-1", ""))])
    let err = waitFor rc.deviceLogin(settings(), fake.asyncTransport(),
      proc(): int64 = 1_000, noSleep, proc(line: string) = discard)
    ck err.contains("offline_access")
    ck not rc.hasLicensingSession

  test "unconfigured, it names what is missing and sends nothing":
    let rc = freshConfig()
    let fake = newFakeHttp(@[])
    var s = settings()
    s.audience = ""
    s.serverUrl = ""
    let err = waitFor rc.deviceLogin(s, fake.asyncTransport(),
      proc(): int64 = 1_000, noSleep, proc(line: string) = discard)
    ck err.contains("the audience")
    ck err.contains("the licensing server's URL")
    ck fake.requests.len == 0

suite "the access token ct activate presents":
  test "no session: says to run ct login, sends nothing":
    let rc = freshConfig()
    let fake = newFakeHttp(@[])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 1_000)
    ck r.outcome == aoNoSession
    ck r.message.contains("ct login")
    ck fake.requests.len == 0

  test "a stored token with time left is used without the network":
    let rc = freshConfig()
    discard signedIn(rc)       # stored at 1_000, expires at 1_900
    let fake = newFakeHttp(@[])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 1_500)
    ck r.outcome == aoReady
    ck r.bearerToken == "AT-1"
    ck fake.requests.len == 0

  test "inside the margin it renews, and a rotated refresh token replaces the old":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(200, tokenAnswer("AT-2", RotatedRefresh))])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(),
                                            1_900 - AccessTokenMarginSeconds)
    ck r.outcome == aoReady
    ck r.bearerToken == "AT-2"
    ck fake.requests[1].body.contains("grant_type=refresh_token")
    ck fake.requests[1].body.contains("refresh_token=" & PlantedRefresh)
    # a renewed token carries the user's organisation too
    ck fake.requests[1].body.contains(encodeUrl(" urn:zitadel:iam:user:resourceowner"))
    ck rc.configText.contains(RotatedRefresh)
    ck not rc.configText.contains(PlantedRefresh)

  test "an answer without a refresh token keeps the old one":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(200, tokenAnswer("AT-3", ""))])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck r.bearerToken == "AT-3"
    ck rc.configText.contains(PlantedRefresh)

  test "a refused session asks for ct login and never echoes the token":
    let rc = freshConfig()
    discard signedIn(rc)
    # An issuer that echoes the request in its refusal: the message must
    # still not carry the token.
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(400, $(%*{"error": "invalid_grant",
                         "error_description": "refresh_token " & PlantedRefresh &
                           " is invalid"}))])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck r.outcome == aoSignInAgain
    ck r.message.contains("ct login")
    ck not r.message.contains(PlantedRefresh)
    ck r.bearerToken == ""

  test "an unreachable issuer keeps the licence and does not ask to sign in":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[response(599, "connection refused")])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck r.outcome == aoUnreachable
    ck r.message.contains("kept")
    ck not r.message.contains(PlantedRefresh)
    ck rc.hasLicensingSession

  test "a 5xx from the token endpoint is not a revoked session":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[
      response(200, discoveryDoc()),
      response(503, "{\"error\":\"temporarily_unavailable\"}")])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck r.outcome == aoUnreachable
    ck not r.message.contains(PlantedRefresh)

  test "forgetting the session keeps the settings":
    let rc = freshConfig()
    discard signedIn(rc)
    rc.forgetLicensingSession()
    ck not rc.hasLicensingSession
    ck not rc.configText.contains(PlantedRefresh)
    ck rc.loadLicensingSettings == settings()

suite "the account's email comes from the issuer when the ID token lacks it":
  proc loginWith(userinfo: HttpResponse; endpoint = Issuer & "/oidc/v1/userinfo"
                ): (string, seq[string], RemoteConfig, int) =
    let rc = freshConfig()
    var doc = parseJson(discoveryDoc())
    if endpoint.len > 0: doc["userinfo_endpoint"] = %endpoint
    var grant = parseJson(tokenAnswer("AT-1", PlantedRefresh))
    grant["id_token"] = %idTokenFor("")
    let fake = newFakeHttp(@[response(200, $doc), response(200, deviceAnswer()),
                             response(200, $grant), userinfo])
    var lines: seq[string]
    let err = waitFor rc.deviceLogin(settings(), fake.asyncTransport(),
      proc(): int64 = 1_000, noSleep, proc(line: string) = lines.add line)
    (err, lines, rc, fake.requests.len)

  test "it is asked for, shown and stored":
    let (err, lines, rc, asked) =
      loginWith(response(200, """{"sub":"u1","email":"fictional.buyer@example.com"}"""))
    ck err == ""
    ck asked == 4
    ck lines[^1] == "Signed in as fictional.buyer@example.com."
    ck rc.licensingEmail == "fictional.buyer@example.com"

  test "no address is never an error":
    for reply in [response(200, """{"sub":"u1"}"""), response(200, "<html>"),
                  response(200, "[]"), response(403, ""), response(599, "no route")]:
      let (err, lines, rc, _) = loginWith(reply)
      ck err == ""
      ck lines[^1] == "Signed in."
      ck rc.hasLicensingSession
    let (err, lines, _, asked) = loginWith(response(200, "{}"), endpoint = "")
    ck err == ""
    ck lines[^1] == "Signed in."
    ck asked == 3

suite "a sign-in travels over https only":
  test "a plain http issuer or licensing server is refused before any request":
    for (issuer, server) in {"http://issuer.test": "https://licensing.test",
                             Issuer: "http://licensing.test"}:
      let rc = freshConfig()
      let fake = newFakeHttp(@[response(200, discoveryDoc())])
      var s = settings()
      s.issuer = issuer
      s.serverUrl = server
      let err = waitFor rc.deviceLogin(s, fake.asyncTransport(),
        proc(): int64 = 1_000, noSleep, proc(line: string) = discard)
      ck err.contains("https")
      ck fake.requests.len == 0

  test "a discovery document cannot send the token elsewhere in the clear":
    var doc = parseJson(discoveryDoc())
    doc["token_endpoint"] = %"http://issuer.test/token"
    let rc = freshConfig()
    let fake = newFakeHttp(@[response(200, $doc)])
    let err = waitFor rc.deviceLogin(settings(), fake.asyncTransport(),
      proc(): int64 = 1_000, noSleep, proc(line: string) = discard)
    ck err.contains("https")
    ck fake.requests.len == 1
    # Nor a renewal, long after the sign-in.
    let signed = freshConfig()
    discard signedIn(signed)
    let later = newFakeHttp(@[response(200, $doc), response(200, tokenAnswer("AT-2", ""))])
    let r = waitFor signed.licensingAccessToken(later.asyncTransport(), 5_000)
    ck r.outcome == aoUnreachable
    ck later.requests.len == 1

suite "two ct at once":
  test "a second ct waits for the renewal under way and uses its result":
    let rc = freshConfig()
    discard signedIn(rc)
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env[HolderEnv] = rc.configFilePath
    let other = startProcess(getAppFilename(), env = env)
    for _ in 1 .. 100:
      if fileExists(rc.configDir / "holding"): break
      sleep(50)
    ck fileExists(rc.configDir / "holding")
    let fake = newFakeHttp(@[response(200, discoveryDoc()),
                             response(400, """{"error":"invalid_grant"}""")])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck other.waitForExit() == 0
    other.close()
    ck r.outcome == aoReady
    ck r.bearerToken == "AT-OTHER"
    ck fake.requests.len == 0                # the spent token was not presented
    ck not rc.licensingSessionLapsed

  test "a refusal of a token replaced meanwhile does not end the new sign-in":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[response(200, discoveryDoc()),
                             response(400, """{"error":"invalid_grant"}""")])
    let inner = fake.asyncTransport()
    let r = waitFor rc.licensingAccessToken(
      (proc(request: HttpRequest): PlatformFuture[HttpResponse] =
        if request.httpMethod == hmPost:
          rc.saveConfigValues({"CodeTracer-Licensing-Refresh-Token": RotatedRefresh,
            "CodeTracer-Licensing-Access-Token": "AT-NEW",
            "CodeTracer-Licensing-Access-Expires-At": "9000"})
        inner(request)), 5_000)
    ck r.outcome == aoReady
    ck r.bearerToken == "AT-NEW"
    ck not rc.licensingSessionLapsed

  test "a renewal does not overwrite a sign-in finished meanwhile":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[response(200, discoveryDoc()),
                             response(200, tokenAnswer("AT-OLD-ISSUER", "RT-OLD-ISSUER"))])
    let inner = fake.asyncTransport()
    let r = waitFor rc.licensingAccessToken(
      (proc(request: HttpRequest): PlatformFuture[HttpResponse] =
        if request.httpMethod == hmPost:
          rc.saveConfigValues({"CodeTracer-Licensing-Refresh-Token": RotatedRefresh,
            "CodeTracer-Licensing-Access-Token": "AT-NEW",
            "CodeTracer-Licensing-Access-Expires-At": "9000",
            LicensingServerUrlKey: "https://other.test"})
        inner(request)), 5_000)
    ck r.bearerToken == "AT-NEW"
    ck r.serverUrl == "https://other.test"
    ck not rc.configText().contains("OLD-ISSUER")

  test "a renewed token is stored when the file read empty meanwhile":
    let rc = freshConfig()
    discard signedIn(rc)
    let fake = newFakeHttp(@[response(200, discoveryDoc()),
                             response(200, tokenAnswer("AT-2", RotatedRefresh))])
    let inner = fake.asyncTransport()
    let r = waitFor rc.licensingAccessToken(
      (proc(request: HttpRequest): PlatformFuture[HttpResponse] =
        if request.httpMethod == hmPost: writeFile(rc.configFilePath, "")
        inner(request)), 5_000)
    ck r.bearerToken == "AT-2"
    ck rc.configText().contains(RotatedRefresh)

  test "a sign-in elsewhere meanwhile: its token goes to its own server":
    let rc = freshConfig()
    discard signedIn(rc)
    # Another process finishes `ct login` to another issuer while it holds the
    # lock this one waits for.
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env[HolderEnv] = rc.configFilePath
    env[HolderServerEnv] = "https://other.test"
    let other = startProcess(getAppFilename(), env = env)
    for _ in 1 .. 100:
      if fileExists(rc.configDir / "holding"): break
      sleep(50)
    let fake = newFakeHttp(@[])
    let r = waitFor rc.licensingAccessToken(fake.asyncTransport(), 5_000)
    ck other.waitForExit() == 0
    other.close()
    ck r.bearerToken == "AT-OTHER"
    ck r.serverUrl == "https://other.test"
    ck fake.requests.len == 0

suite "text a server sent":
  test "no control, no reordering, no endless line":
    ck displayText("a\x1b[31mb\r\nc\x7F\t") == "a[31mbc"
    ck displayText("x\u202Ey\u2066z\u0085\u200B") == "xyz"
    ck displayText("Zürich 東京") == "Zürich 東京"
    ck displayText("\xFF\xC3") == "??"
    ck displayText("abcdef", 3) == "abc..."
    let rc = freshConfig()
    expect ValueError:
      rc.saveConfigValue("K", "v\nCodeTracer-Licensing-Issuer=https://evil.test")
    ck not rc.configText.contains("evil")

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
