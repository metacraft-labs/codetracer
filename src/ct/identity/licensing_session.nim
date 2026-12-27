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
## verified (shown to the person, so "no licence" can say for which account).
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

import std/[asyncdispatch, json, options, strutils]

import nim_everywhere/http
import ./oidc
import ./http_transport
import ./licensing_defaults
import ../online_sharing/remote_config

const
  LicensingIssuerKey* = "CodeTracer-Licensing-Issuer"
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

func bearerToken*(r: AccessResult): string = r.token
  ## The access token, for the `Authorization` header and nothing else.

func isConfigured*(s: LicensingSettings): bool =
  s.issuer.len > 0 and s.clientId.len > 0 and s.audience.len > 0 and
    s.serverUrl.len > 0

func missingSettings*(s: LicensingSettings): seq[string] =
  if s.issuer.len == 0: result.add "the issuer"
  if s.clientId.len == 0: result.add "the client id"
  if s.audience.len == 0: result.add "the audience"
  if s.serverUrl.len == 0: result.add "the licensing server's URL"

func licensingScopes*(audience: string): string =
  ## `oidc.DefaultScopes` plus Zitadel's project-audience scope (header).
  doAssert audience.len > 0, "the licensing audience has no default"
  DefaultScopes & " urn:zitadel:iam:org:project:id:" & audience & ":aud"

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

proc loadLicensingSettings*(rc: RemoteConfig): LicensingSettings =
  settingsOrDefaults(
    LicensingSettings(
      issuer: rc.readConfigValue(LicensingIssuerKey),
      clientId: rc.readConfigValue(LicensingClientIdKey),
      audience: rc.readConfigValue(LicensingAudienceKey),
      caFile: rc.readConfigValue(LicensingCaFileKey),
      serverUrl: rc.readConfigValue(LicensingServerUrlKey)),
    LicensingSettings(
      issuer: DefaultLicensingIssuer,
      clientId: DefaultLicensingClientId,
      audience: DefaultLicensingAudience,
      serverUrl: DefaultLicensingServer))

proc saveLicensingSettings*(rc: RemoteConfig; s: LicensingSettings) =
  rc.saveConfigValue(LicensingIssuerKey, s.issuer)
  rc.saveConfigValue(LicensingClientIdKey, s.clientId)
  rc.saveConfigValue(LicensingAudienceKey, s.audience)
  rc.saveConfigValue(LicensingCaFileKey, s.caFile)
  rc.saveConfigValue(LicensingServerUrlKey, s.serverUrl)

proc hasLicensingSession*(rc: RemoteConfig): bool =
  ## Whether a Zitadel session exists. While none does, `ct activate` keeps
  ## the sharing service's path (CTSS-M1: the fallback is there only
  ## while no such session exists).
  rc.loadLicensingSettings().isConfigured and
    rc.readConfigValue(LicensingRefreshKey).len > 0

proc licensingSessionLapsed*(rc: RemoteConfig): bool =
  ## Whether the issuer refused the stored session the last time it was used.
  rc.readConfigValue(LicensingLapsedKey) == "1"

proc licensingEmail*(rc: RemoteConfig): string =
  rc.readConfigValue(LicensingEmailKey)

proc forgetLicensingSession*(rc: RemoteConfig) =
  ## The session ends; the configuration stays, so `ct login` signs in again
  ## at the same issuer.
  rc.saveConfigValue(LicensingRefreshKey, "")
  rc.saveConfigValue(LicensingAccessKey, "")
  rc.saveConfigValue(LicensingAccessExpiresKey, "")

proc expireLicensingAccessToken*(rc: RemoteConfig) =
  ## Make the next `licensingAccessToken` renew, e.g. after the licensing
  ## server refused the stored one.
  rc.saveConfigValue(LicensingAccessExpiresKey, "0")

proc storeGrant(rc: RemoteConfig; grant: TokenGrant; nowUnix: int64) =
  ## A refresh may rotate the refresh token (Zitadel does): the new one
  ## replaces the old, and an answer without one keeps the old.
  if grant.hasRefresh:
    rc.saveConfigValue(LicensingRefreshKey, grant.secretRefreshToken)
  rc.saveConfigValue(LicensingAccessKey, grant.secretAccessToken)
  let expires = if grant.expiresAt > 0: grant.expiresAt else: nowUnix
  rc.saveConfigValue(LicensingAccessExpiresKey, $expires)
  rc.saveConfigValue(LicensingLapsedKey, "")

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

proc deviceLogin*(rc: RemoteConfig; settings: LicensingSettings;
                  transport: HttpAsyncTransport;
                  nowUnix: proc(): int64;
                  sleepSeconds: proc(seconds: int): Future[void];
                  output: LoginOutput): Future[string] {.async.} =
  ## RFC 8628 against the licensing issuer. Returns "" or a sentence.
  ## On success the settings and the session are stored.
  if not settings.isConfigured:
    return "the licensing sign-in is not configured: " &
      settings.missingSettings.join(", ") & " missing"
  let client = newOidcClient(transport, settings.issuer, settings.clientId,
                             licensingScopes(settings.audience))
  let discoveryError = await client.discover()
  if discoveryError.len > 0:
    return discoveryError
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
  rc.saveLicensingSettings(settings)
  rc.storeGrant(granted.grant, nowUnix())
  let email = emailOf(granted.grant.idToken)
  rc.saveConfigValue(LicensingEmailKey, email)
  output("Signed in" & (if email.len > 0: " as " & email else: "") & ".")
  ""

proc licensingAccessToken*(rc: RemoteConfig; transport: HttpAsyncTransport;
                           nowUnix: int64): Future[AccessResult] {.async.} =
  ## The access token for the licensing server: the stored one while it has
  ## more than `AccessTokenMarginSeconds` left, else one renewed with the
  ## refresh token (which may rotate it).
  let settings = rc.loadLicensingSettings()
  let refresh = rc.readConfigValue(LicensingRefreshKey)
  if not settings.isConfigured or refresh.len == 0:
    return AccessResult(outcome: aoNoSession,
      message: "You are not signed in to your CodeTracer licence. Run `ct login`.")
  let stored = rc.readConfigValue(LicensingAccessKey)
  var expires = 0'i64
  try: expires = parseBiggestInt(rc.readConfigValue(LicensingAccessExpiresKey))
  except ValueError: expires = 0
  if stored.len > 0 and expires - AccessTokenMarginSeconds > nowUnix:
    return AccessResult(outcome: aoReady, token: stored)

  let client = newOidcClient(transport, settings.issuer, settings.clientId,
                             licensingScopes(settings.audience))
  let discoveryError = await client.discover()
  if discoveryError.len > 0:
    return AccessResult(outcome: aoUnreachable,
      message: "The sign-in service could not be reached (" & discoveryError &
        "). Your current licence is kept; try again later.")
  let renewed = await client.refreshGrant(refresh)
  if renewed.error.len > 0:
    let code = oauthErrorCode(renewed.error)
    if code in ["invalid_grant", "invalid_client", "unauthorized_client"]:
      rc.saveConfigValue(LicensingLapsedKey, "1")
      return AccessResult(outcome: aoSignInAgain,
        message: "Your CodeTracer sign-in has expired or was revoked (" & code &
          "). Run `ct login` to sign in again.")
    return AccessResult(outcome: aoUnreachable,
      message: "Your sign-in could not be renewed just now" &
        (if code.len > 0: " (" & code & ")" else: "") &
        ". Your current licence is kept; try again later.")
  if renewed.grant.secretAccessToken.len == 0:
    return AccessResult(outcome: aoUnreachable,
      message: "The sign-in service returned no access token. Your current " &
        "licence is kept; try again later.")
  rc.storeGrant(renewed.grant, nowUnix)
  AccessResult(outcome: aoReady, token: renewed.grant.secretAccessToken)

proc newLicensingTransport*(settings: LicensingSettings): HttpAsyncTransport =
  newIssuerHttpTransport(settings.caFile)
