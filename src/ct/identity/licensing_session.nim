## The licensing session: `ct login` at login.metacraft-labs.com for the
## Metacraft licensing server's audience, and the access token `ct activate`
## and the background renewal present to it.
##
## Specification: codetracer-pm `spec/Planned-Features/CodeTracer-Identity.md`
## §5 (the flow is selected by measurement; this module is the device grant
## half) and `CodeTracer-End-User-Licensing.md` §3.3.2a (the access token is a
## JWT whose `aud` holds the licensing audience, the Zitadel project the
## CodeTracer client belongs to), and the
## CTSS-M1 milestone of codetracer-pm
## `milestones/2026-12-21-CodeTracer-Shared-Services.milestones.org`.
##
## WHAT IS STORED, AND WHERE. In the remote config file, beside the sharing
## service's bearer token and as that token is stored (`remote_config`: an
## owner-only `key=value` file, written through `config_file_write`):
## the issuer, the client id, the audience, the CA file and the licensing
## server's URL (configuration, not secrets), the refresh token (the session
## itself), the current access token and its expiry, and the email the issuer
## reports (shown to the person, so "no licence" can say for which account).
##
## ONE REFRESH AT A TIME. The issuer rotates the refresh token on every use, so
## two `ct` processes presenting the same one would end the session. Reading
## the token, renewing it and storing its successor happen under one lock
## between processes (`SessionLockFileName`), and whoever waited reads again.
##
## HTTPS ONLY. `httpsOnly` wraps every transport here: a token travels over
## https, or over http to this computer itself, whatever the settings or the
## issuer's discovery document say.
##
## THE REFRESH TOKEN NEVER LEAVES THE FILE AND THE TOKEN ENDPOINT. No message
## this module returns or prints carries it, and an error from the issuer is
## reported by its OAuth error code, never by echoing a request. The test
## (`licensing_session_test.nim`) plants a recognisable token and searches
## every message.
##
## THE AUDIENCE. Zitadel puts a project id in an access token's `aud` when
## the client asks for the reserved scope
## `urn:zitadel:iam:org:project:id:<project id>:aud`; the licensing server
## admits only tokens whose `aud` holds its audience. The scope is built from
## the configured audience. A released build's four values are set in
## `licensing_defaults.nim`; while that is empty nothing is guessed, because a
## guessed audience is a token the server refuses, which is the check `aud`
## exists to make.
##
## THE USER'S ORGANISATION. The client also asks for Zitadel's reserved scope
## `urn:zitadel:iam:user:resourceowner`, which puts the id of the organisation
## that owns the signed-in user in the access token
## (`urn:zitadel:iam:user:resourceowner:id`). The licensing server needs it to
## decide whose licences the user may fetch, and refuses a token without it.
## Zitadel adds the claim to an access token only when the scope is requested,
## and both grants here (the device grant and the refresh grant) send the same
## scopes. https://zitadel.com/docs/apis/openidoauth/scopes

import std/[asyncdispatch, json, options, os, strutils]

import nim_everywhere/http
import nim_everywhere/platform
import nim_everywhere/async_compat
import ./oidc
import ./http_transport
import ./licensing_defaults
import ../online_sharing/remote_config
import ../utilities/[bounded_http, display_text, file_lock]

export remote_config.LicensingIssuerKey

const
  LicensingClientIdKey* = "CodeTracer-Licensing-Client-Id"
  LicensingAudienceKey* = "CodeTracer-Licensing-Audience"
  LicensingCaFileKey* = "CodeTracer-Licensing-Ca-File"
  LicensingServerUrlKey* = "CodeTracer-Licensing-Server-Url"
  LicensingEmailKey* = "CodeTracer-Licensing-Email"
  LicensingRefreshKey = "CodeTracer-Licensing-Refresh-Token"
  LicensingAccessKey = "CodeTracer-Licensing-Access-Token"
  LicensingAccessExpiresKey = "CodeTracer-Licensing-Access-Expires-At"
  LicensingLapsedKey = "CodeTracer-Licensing-Session-Lapsed"
    ## Set when the issuer refused the session, so a later command can say
    ## "run `ct login` again" without the network; cleared by a new grant.

  SessionLockFileName* = "licensing-session.lock"
  SessionLockWaitMs = 45_000
    ## Longer than one renewal can take (two requests, each bounded by
    ## `http_transport.DefaultRequestTimeoutMs`).

  MaxLineRunes* = 600
    ## A whole line shown to the person (a sign-in address can be long).

  AccessTokenMarginSeconds* = 60
    ## An access token closer than this to its `exp` is renewed before use:
    ## a token that expires between the check and the request, or a clock that
    ## is a little off, is a refusal the person did not cause.

type
  LicensingSettings* = object
    issuer*: string
    clientId*: string
    audience*: string
    caFile*: string
      ## The issuer's CA, for a local or staging issuer; empty uses the
      ## system's trust store.
    serverUrl*: string
      ## The licensing server's public origin, e.g. `https://licensing.example`.

  AccessOutcome* = enum
    aoReady          ## a token is ready
    aoNoSession      ## no licensing session: `ct login` has not run against it
    aoSignInAgain    ## the issuer refused the session (expired, revoked)
    aoUnreachable    ## the issuer could not be reached; try again later

  AccessResult* = object
    outcome*: AccessOutcome
    message*: string
      ## A sentence for the person; never carries a token.
    token: string
    serverUrl*: string
      ## The licensing server the token is for: a sign-in elsewhere may have
      ## replaced both since the caller read its settings.

func bearerToken*(r: AccessResult): string = r.token
  ## The access token, for the `Authorization` header and nothing else.

func isConfigured*(s: LicensingSettings): bool =
  s.issuer.len > 0 and s.clientId.len > 0 and s.audience.len > 0 and
    s.serverUrl.len > 0

proc plainHttpProblem*(what, url: string): string =
  ## Why `url` may not carry a sign-in or a licence, or "".
  if downloadUrlProblem(url).len == 0: "" else:
    what & displayText(url) & " must be an https address (http only for this " &
      "computer itself), so nothing was sent to it"

proc httpsOnly*(transport: HttpAsyncTransport): HttpAsyncTransport =
  ## `transport`, refusing any other address before a byte is sent (header).
  result = proc(request: HttpRequest): PlatformFuture[HttpResponse] =
    let problem = plainHttpProblem("", request.url)
    if problem.len > 0:
      newCompletedFuture(response(TransportFailureStatus, problem))
    else:
      transport(request)

func missingSettings*(s: LicensingSettings): seq[string] =
  if s.issuer.len == 0: result.add "the issuer"
  if s.clientId.len == 0: result.add "the client id"
  if s.audience.len == 0: result.add "the audience"
  if s.serverUrl.len == 0: result.add "the licensing server's URL"

const UserOrganisationScope* = "urn:zitadel:iam:user:resourceowner"
  ## Asks for the user's organisation in the access token (header).

proc accessTokenNamesUserOrganisation*(accessToken: string): bool =
  ## Whether an access token carries the user's organisation
  ## (`urn:zitadel:iam:user:resourceowner:id`, what `UserOrganisationScope`
  ## asks for). Read without checking the signature: the licensing server
  ## verified the token and refused it, and this only chooses what the user
  ## is told about that refusal. An unreadable token answers false.
  if accessToken.len > MaxCompactJwsLen: return false
  let parts = accessToken.split('.')
  if parts.len != 3: return false
  try:
    let id = parseJson(decodeSegment(parts[1])){UserOrganisationScope & ":id"}
    result = id != nil and id.kind == JString and id.getStr.len > 0
  except CatchableError:
    result = false

func licensingScopes*(audience: string): string =
  ## `oidc.DefaultScopes` plus Zitadel's project-audience scope and its
  ## user-organisation scope (header).
  doAssert audience.len > 0, "the licensing audience has no default"
  DefaultScopes & " urn:zitadel:iam:org:project:id:" & audience & ":aud " &
    UserOrganisationScope

func settingsOrDefaults*(stored, defaults: LicensingSettings): LicensingSettings =
  ## The stored settings, or the build's when nothing is stored. As one set:
  ## an issuer's client id and audience mean nothing at another issuer, so a
  ## partly stored sign-in is reported as incomplete, never filled in.
  if stored.issuer.len == 0 and stored.clientId.len == 0 and
      stored.audience.len == 0 and stored.serverUrl.len == 0:
    result = defaults
    if stored.caFile.len > 0: result.caFile = stored.caFile
  else:
    result = stored

func withOptions*(base: LicensingSettings; issuer, clientId, audience, caFile,
                  serverUrl: Option[string]): LicensingSettings =
  ## `base` with the values given on the command line. Naming another issuer
  ## starts from nothing, for the reason above: what is not given with it is
  ## then reported as missing instead of taken from the previous issuer.
  if issuer.isNone or issuer.get == base.issuer:
    result = base
  if issuer.isSome: result.issuer = issuer.get
  if clientId.isSome: result.clientId = clientId.get
  if audience.isSome: result.audience = audience.get
  if caFile.isSome: result.caFile = caFile.get
  if serverUrl.isSome: result.serverUrl = serverUrl.get

type StoredSession = object
  ## What the file held at one moment, so a token is never paired with the
  ## settings of another sign-in.
  settings: LicensingSettings
  refresh, access: string
  accessExpires: int64

proc storedSession(rc: RemoteConfig): StoredSession =
  let v = rc.readConfigValues([LicensingIssuerKey, LicensingClientIdKey,
    LicensingAudienceKey, LicensingCaFileKey, LicensingServerUrlKey,
    LicensingRefreshKey, LicensingAccessKey, LicensingAccessExpiresKey])
  result.refresh = v[5]
  result.access = v[6]
  try: result.accessExpires = parseBiggestInt(v[7])
  except ValueError: result.accessExpires = 0
  result.settings = settingsOrDefaults(
    LicensingSettings(issuer: v[0], clientId: v[1], audience: v[2],
                      caFile: v[3], serverUrl: v[4]),
    LicensingSettings(
      issuer: DefaultLicensingIssuer,
      clientId: DefaultLicensingClientId,
      audience: DefaultLicensingAudience,
      serverUrl: DefaultLicensingServer))

proc loadLicensingSettings*(rc: RemoteConfig): LicensingSettings =
  rc.storedSession().settings

func settingsPairs(s: LicensingSettings): seq[(string, string)] =
  @[(LicensingIssuerKey, s.issuer), (LicensingClientIdKey, s.clientId),
    (LicensingAudienceKey, s.audience), (LicensingCaFileKey, s.caFile),
    (LicensingServerUrlKey, s.serverUrl)]

proc saveLicensingSettings*(rc: RemoteConfig; s: LicensingSettings) =
  rc.saveConfigValues(settingsPairs(s))

proc hasLicensingSession*(rc: RemoteConfig): bool =
  ## Whether a Zitadel session exists. While none does, `ct activate` keeps
  ## the sharing service's path (CTSS-M1: the fallback is there only
  ## while no such session exists).
  let s = rc.storedSession()
  s.settings.isConfigured and s.refresh.len > 0

proc licensingSessionLapsed*(rc: RemoteConfig): bool =
  ## Whether the issuer refused the stored session the last time it was used.
  rc.readConfigValue(LicensingLapsedKey) == "1"

proc markLicensingSessionLapsed*(rc: RemoteConfig) =
  ## The stored session cannot be used again, and only `ct login` mends it:
  ## said by `licensingSessionLapsed` until the next grant succeeds. For a
  ## refusal by the licensing server that a renewal cannot cure (a session
  ## signed in before the client asked for what the server now needs).
  rc.saveConfigValue(LicensingLapsedKey, "1")

proc licensingEmail*(rc: RemoteConfig): string =
  rc.readConfigValue(LicensingEmailKey)

proc forgetLicensingSession*(rc: RemoteConfig) =
  ## The session ends; the configuration stays, so `ct login` signs in again
  ## at the same issuer.
  rc.saveConfigValues({LicensingRefreshKey: "", LicensingAccessKey: "",
                       LicensingAccessExpiresKey: ""})

proc expireLicensingAccessToken*(rc: RemoteConfig) =
  ## Make the next `licensingAccessToken` renew, e.g. after the licensing
  ## server refused the stored one.
  rc.saveConfigValue(LicensingAccessExpiresKey, "0")

func grantPairs(grant: TokenGrant; nowUnix: int64): seq[(string, string)] =
  ## A refresh may rotate the refresh token (Zitadel does): the new one
  ## replaces the old, and an answer without one keeps the old.
  if grant.hasRefresh:
    result.add (LicensingRefreshKey, grant.secretRefreshToken)
  let expires = if grant.expiresAt > 0: grant.expiresAt else: nowUnix
  result.add (LicensingAccessKey, grant.secretAccessToken)
  result.add (LicensingAccessExpiresKey, $expires)
  result.add (LicensingLapsedKey, "")

proc oauthErrorCode(detail: string): string =
  ## The RFC 6749 §5.2 `error` code inside an issuer's refusal, or "".
  let start = detail.find('{')
  if start < 0: return ""
  try:
    let node = parseJson(detail[start .. ^1])
    if node.kind == JObject and node{"error"} != nil and
        node{"error"}.kind == JString:
      return node{"error"}.getStr
  except CatchableError:
    discard
  ""

proc emailOf(idToken: string): string =
  ## The `email` claim of the ID token the issuer just returned over TLS from
  ## its token endpoint, shown to the person as the account they signed in
  ## with. It decides nothing: the licensing server checks the access token's
  ## own signature and claims, and this is only the name on the screen.
  try:
    let parts = parseJwt(idToken, VerifiableAlgs)
    let e = parts.claims{"email"}
    if e != nil and e.kind == JString: return e.getStr
  except CatchableError:
    discard
  ""

type
  LoginOutput* = proc(line: string)
    ## Where the person's prompts go. Injected so a test can read every line.

proc signIn(rc: RemoteConfig; settings: LicensingSettings;
            transport: HttpAsyncTransport;
            nowUnix: proc(): int64;
            sleepSeconds: proc(seconds: int): Future[void];
            output: LoginOutput): Future[string] {.async.} =
  if not settings.isConfigured:
    return "the licensing sign-in is not configured: " &
      settings.missingSettings.join(", ") & " missing"
  for (what, url) in {"the sign-in service at ": settings.issuer,
                      "the licensing server at ": settings.serverUrl}:
    let problem = plainHttpProblem(what, url)
    if problem.len > 0: return problem
  let client = newOidcClient(transport, settings.issuer, settings.clientId,
                             licensingScopes(settings.audience))
  let discoveryError = await client.discover()
  if discoveryError.len > 0:
    return discoveryError
  # Said now, not after the person has approved the sign-in.
  let tokenProblem = plainHttpProblem("the sign-in service's token address ",
                                      client.config.tokenEndpoint)
  if tokenProblem.len > 0: return tokenProblem
  let started = await client.beginDeviceAuthorization(nowUnix())
  if started.error.len > 0:
    return started.error
  output(started.auth.displayPrompt)
  if started.auth.verificationUriComplete.len > 0:
    output("Or open " & started.auth.verificationUriComplete)
  output("Waiting for the sign-in to be approved...")
  let granted = await client.awaitDeviceGrant(started.auth, nowUnix,
                                              sleepSeconds)
  if granted.error.len > 0:
    return granted.error
  if granted.grant.secretAccessToken.len == 0:
    return "the issuer returned no access token for the licensing server"
  if not granted.grant.hasRefresh:
    return "the issuer returned no refresh token, so CodeTracer could not " &
      "renew its licence without asking you to sign in again; the client " &
      "must be allowed the offline_access scope"
  var email = displayText(emailOf(granted.grant.idToken))
  block:
    # A renewal running now must not write its older session over this one.
    var lock = acquireFileLock(rc.configDir / SessionLockFileName, SessionLockWaitMs)
    defer: lock.release()
    rc.saveConfigValues(settingsPairs(settings) & grantPairs(granted.grant, nowUnix()) &
                        @[(LicensingEmailKey, email)])
  # The session is stored; the name is a courtesy, and its absence is not an
  # error.
  if email.len == 0:
    email = displayText(await client.fetchUserinfoEmail(
      granted.grant.secretAccessToken))
    if email.len > 0:
      rc.saveConfigValue(LicensingEmailKey, email)
  output("Signed in" & (if email.len > 0: " as " & email else: "") & ".")
  ""

proc deviceLogin*(rc: RemoteConfig; settings: LicensingSettings;
                  transport: HttpAsyncTransport;
                  nowUnix: proc(): int64;
                  sleepSeconds: proc(seconds: int): Future[void];
                  output: LoginOutput): Future[string] {.async.} =
  ## RFC 8628 against the licensing issuer. Returns "" or a sentence.
  ## On success the settings and the session are stored. Every line, shown or
  ## returned, may quote the issuer, so each goes through `displayText`.
  let error = await signIn(rc, settings, httpsOnly(transport), nowUnix,
    sleepSeconds, proc(line: string) = output(displayText(line, MaxLineRunes)))
  return displayText(error, MaxLineRunes)

proc licensingAccessToken*(rc: RemoteConfig; transport: HttpAsyncTransport;
                           nowUnix: int64): Future[AccessResult] {.async.} =
  ## The access token for the licensing server: the stored one while it has
  ## more than `AccessTokenMarginSeconds` left, else one renewed with the
  ## refresh token (which may rotate it).
  func signedIn(s: StoredSession): bool =
    s.settings.isConfigured and s.refresh.len > 0
  func ready(s: StoredSession): bool =
    s.signedIn and s.access.len > 0 and
      s.accessExpires - AccessTokenMarginSeconds > nowUnix
  func asReady(s: StoredSession): AccessResult =
    AccessResult(outcome: aoReady, token: s.access, serverUrl: s.settings.serverUrl)
  let before = rc.storedSession()
  if before.ready:
    return before.asReady

  # From here to the return, one process at a time (header). What another one
  # stored meanwhile is read below, its settings included.
  var lock = acquireFileLock(rc.configDir / SessionLockFileName, SessionLockWaitMs)
  defer: lock.release()
  let session = rc.storedSession()
  let settings = session.settings
  if not session.signedIn:
    return AccessResult(outcome: aoNoSession,
      message: "You are not signed in to your CodeTracer licence. Run `ct login`.")
  if session.ready:
    return session.asReady
  if not lock.held and not lock.noLocks:
    return AccessResult(outcome: aoUnreachable,
      message: "Your sign-in could not be renewed just now: another CodeTracer " &
        "is renewing it, or " & displayText(rc.configDir) & " cannot be written. " &
        "Your current licence is kept; try again later.")

  let client = newOidcClient(httpsOnly(transport), settings.issuer, settings.clientId,
                             licensingScopes(settings.audience))
  let discoveryError = await client.discover()
  if discoveryError.len > 0:
    return AccessResult(outcome: aoUnreachable,
      message: "Your sign-in could not be renewed: " &
        displayText(discoveryError, MaxLineRunes) &
        ". Your current licence is kept.")
  let renewed = await client.refreshGrant(session.refresh)
  if renewed.error.len > 0:
    let code = displayText(oauthErrorCode(renewed.error), 40)
    let present = rc.storedSession()
    if present.refresh != session.refresh:
      # `ct login` finished meanwhile: that session stands, not this refusal.
      if present.ready:
        return present.asReady
    elif code in ["invalid_grant", "invalid_client", "unauthorized_client"]:
      rc.saveConfigValue(LicensingLapsedKey, "1")
      return AccessResult(outcome: aoSignInAgain,
        message: "Your CodeTracer sign-in has expired or was revoked (" & code &
          "). Run `ct login` to sign in again.")
    return AccessResult(outcome: aoUnreachable,
      message: "Your sign-in could not be renewed just now" &
        (if code.len > 0: " (" & code & ")"
         elif renewed.unreached: ": " & displayText(renewed.error, MaxLineRunes)
         else: "") &
        ". Your current licence is kept; try again later.")
  if renewed.grant.secretAccessToken.len == 0:
    return AccessResult(outcome: aoUnreachable,
      message: "The sign-in service returned no access token. Your current " &
        "licence is kept; try again later.")
  let present = rc.storedSession()
  if present.refresh.len > 0 and present.refresh != session.refresh:
    # A `ct login` that stopped waiting for the lock: its session stands, and
    # these tokens, of the one it replaced, are not written over it. A file
    # that reads empty is no other session: the token sent is spent, so the
    # new one must be stored.
    if present.ready:
      return present.asReady
    return AccessResult(outcome: aoUnreachable,
      message: "Your sign-in changed while it was being renewed. Your current " &
        "licence is kept; try again.")
  rc.saveConfigValues(grantPairs(renewed.grant, nowUnix))
  AccessResult(outcome: aoReady, token: renewed.grant.secretAccessToken,
               serverUrl: settings.serverUrl)

proc newLicensingTransport*(settings: LicensingSettings): HttpAsyncTransport =
  newIssuerHttpTransport(settings.caFile)
