## The device authorization grant, and when it engages — ID2.
##
## `CodeTracer-Identity.md` §5, as rewritten on 2026-08-31: desktop CodeTracer
## and the `ct` CLI sign in by **loopback redirect**, and fall back to the
## **device authorization grant** (RFC 8628) only where loopback *cannot run*.
##
## ## This is the flow for when the better flow cannot run
##
## It is not a better flow. It is strictly worse to use — the person copies a
## short code into a browser by hand and the application polls — and it exists
## because it is the only one that works with no launchable browser and no
## shared loopback address. `ct` over SSH, inside a container, on a headless
## build machine: there the user's browser is on a different computer, so
## `127.0.0.1` means a different machine entirely.
##
## §5 was previously titled "Desktop Cannot Redirect" and prescribed this flow
## unconditionally. That was overtaken by code shipping on `stable`:
## `src/ct/online_sharing/authenticate.nim` binds a loopback socket and
## redirects through the user's own browser, which is RFC 8252 §7.3 — the
## pattern the native-apps BCP recommends — and it keeps credentials out of our
## process exactly as well as this one does.
##
## ## Selection is MEASURED, never configured
##
## `selectFlow` takes a `DesktopCapability` and nothing else. There is no flag,
## no environment variable and no configuration key that can choose the flow,
## and that absence is a hard requirement rather than a preference:
##
##   * an environment variable that changes which authentication path runs is
##     one line from one that disables authentication, and the two are
##     indistinguishable to a reviewer reading the call site. This codebase
##     already carries `CT_LICENSE_DEV_NO_FFI`, which disables licensing
##     enforcement at runtime, so the pattern is not hypothetical here;
##   * a knob saying "use the device grant" would make the weaker flow
##     reachable while the stronger one works, which is the one state neither
##     flow's threat model covers.
##
## `DesktopCapability` therefore has exactly TWO fields, both of them
## measurements, and `test_device_grant.nim` asserts that count — a third field
## called anything like `forceDeviceGrant` fails the suite rather than shipping.
## `ci/test/identity-no-escape-hatch.sh` asserts the other half: nothing in this
## directory reads the environment at all.
##
## ## What is pure here and what is not
##
## Everything. Parsing a response, classifying a poll, computing the next
## interval and deciding whether the window has closed are all functions of
## their arguments — including the clock, which is passed in. The polling loop
## and the HTTP calls belong to the caller, for the reason `session.nim` gives:
## a module that can await can be handed something that fetches, and this one
## must not be.

import std/[json, strutils]

const
  DefaultPollInterval* = 5
    ## RFC 8628 §3.2: "interval — OPTIONAL. The minimum amount of time in
    ## seconds that the client SHOULD wait between polling requests... If no
    ## value is provided, clients MUST use 5 as the default."
  SlowDownIncrement* = 5
    ## RFC 8628 §3.5: on `slow_down` the client "MUST increase the polling
    ## interval by 5 seconds for this and all subsequent requests".
  MaxPollInterval* = 60
    ## Not in the RFC. A server that answers `slow_down` forever would
    ## otherwise drive the interval up without bound; capping it keeps the
    ## deadline check below meaningful rather than letting a single sleep
    ## outlast the whole window.

type
  DesktopCapability* = object
    ## What the host can actually do. Both fields are MEASUREMENTS — the
    ## result of trying to bind a loopback listener and of looking for a
    ## browser this process can launch — never settings.
    ##
    ## EXACTLY TWO FIELDS, ASSERTED. A third one would be the configuration
    ## this design exists to refuse.
    canBindLoopback*: bool
    canLaunchBrowser*: bool

  SignInFlow* = enum
    sfLoopbackRedirect
      ## The default. RFC 8252 §7.3.
    sfDeviceGrant
      ## The fallback, for hosts where loopback cannot run.

  DeviceAuthorization* = object
    ## RFC 8628 §3.2's response. Fields unexported: the device code is a
    ## SECRET and the user code is not, and a type whose fields are all equally
    ## reachable invites showing the wrong one.
    deviceCodeField: string
    userCodeField: string
    verificationUriField: string
    verificationUriCompleteField: string
    expiresAtField: int64
    intervalField: int

  PollOutcome* = enum
    poPending
      ## `authorization_pending`. Keep polling at the current interval.
    poSlowDown
      ## `slow_down`. Keep polling, but slower — and the increase PERSISTS.
    poComplete
      ## An ID token was issued.
    poNoIdentity
      ## The issuer returned a token response with NO `id_token`. Terminal,
      ## and deliberately not `poComplete` or `poMalformed`.
      ##
      ## It is not complete: this flow exists to learn who the user is, and a
      ## response carrying only an `access_token` authorises calls without
      ## saying whose they are. Treating it as success would leave the client
      ## signed in to nobody.
      ##
      ## It is not malformed either, and the difference is what a person gets
      ## told. The response is a perfectly well-formed RFC 6749 §5.1 token
      ## response; what is missing is the `openid` scope, which is a
      ## CONFIGURATION fact about how this client is registered at the issuer.
      ## "the authorization server sent a response this client does not
      ## understand" would send whoever is debugging it to read a parser.
    poDenied
      ## `access_denied`. The person said no; stop.
    poExpired
      ## `expired_token`, or our own clock says the window closed.
    poMalformed
      ## Not a shape RFC 8628 defines. Stop, rather than guess.

# ---------------------------------------------------------------------------
# THE SELECTION. One function, two measurements, no configuration.
# ---------------------------------------------------------------------------
func selectFlow*(capability: DesktopCapability): SignInFlow =
  ## Loopback needs BOTH a browser this process can launch and a loopback
  ## address the user's browser can reach. Either one missing takes the
  ## fallback; nothing else participates.
  if capability.canBindLoopback and capability.canLaunchBrowser:
    sfLoopbackRedirect
  else:
    sfDeviceGrant

func fallbackReason*(capability: DesktopCapability): string =
  ## Why the fallback engaged, for the message the user sees. Empty when it did
  ## not. A fallback that cannot say why it happened is indistinguishable to a
  ## user from one that happened for no reason.
  if selectFlow(capability) == sfLoopbackRedirect:
    return ""
  if not capability.canBindLoopback and not capability.canLaunchBrowser:
    return "no loopback address could be bound and no browser could be launched"
  if not capability.canBindLoopback:
    return "no loopback address could be bound"
  "no browser could be launched"

# ---------------------------------------------------------------------------
# Accessors. The device code is deliberately awkward to reach.
# ---------------------------------------------------------------------------
func userCode*(a: DeviceAuthorization): string = a.userCodeField
func verificationUri*(a: DeviceAuthorization): string = a.verificationUriField
func verificationUriComplete*(a: DeviceAuthorization): string =
  a.verificationUriCompleteField
func expiresAt*(a: DeviceAuthorization): int64 = a.expiresAtField
func pollInterval*(a: DeviceAuthorization): int = a.intervalField

func secretDeviceCode*(a: DeviceAuthorization): string =
  ## Named to be conspicuous at every call site. This is the bearer secret the
  ## client exchanges for a token; it is NOT the code the person types, and
  ## showing it — on screen, in a log, in a screenshot of a terminal — hands
  ## the session to anyone who can read it.
  a.deviceCodeField

func displayPrompt*(a: DeviceAuthorization): string =
  ## The whole user-facing text, built here so that no caller has to decide
  ## which code is safe to show. `test_device_grant.nim` asserts this never
  ## contains the device code — a behavioural check rather than a naming
  ## convention, because a naming convention is not enforcement.
  "To sign in, visit " & a.verificationUriField &
    " and enter the code " & a.userCodeField

# ---------------------------------------------------------------------------
# Parsing. Both parsers use a BARE `except:`, and CONTRIBUTING.md says why: on
# the C backend `parseJson` raises `JsonParsingError`, a `CatchableError`; on
# the JS backend it defers to V8's `JSON.parse`, which throws a raw
# `SyntaxError` that no Nim exception type matches. This module runs on both
# backends and parses input that arrives over the network, so the narrow form
# would be a crash on the backend the renderer ships on.
# ---------------------------------------------------------------------------
proc parseDeviceAuthorization*(payload: string; nowUnix: int64;
                               auth: var DeviceAuthorization): string =
  ## Returns an error sentence, or "" and fills `auth`. `expires_in` is
  ## converted to an ABSOLUTE deadline here, against the clock passed in, so
  ## that nothing downstream has to remember when polling started.
  var node: JsonNode
  try:
    node = parseJson(payload)
  except:
    return "the device authorization response is not valid JSON"
  if node.kind != JObject:
    return "the device authorization response is not a JSON object"

  func str(n: JsonNode; key: string): string =
    let f = n{key}
    if f.isNil or f.kind != JString: "" else: f.getStr

  func num(n: JsonNode; key: string): int64 =
    let f = n{key}
    if f.isNil or f.kind != JInt: 0'i64 else: f.getBiggestInt

  auth.deviceCodeField = str(node, "device_code")
  auth.userCodeField = str(node, "user_code")
  auth.verificationUriField = str(node, "verification_uri")
  auth.verificationUriCompleteField = str(node, "verification_uri_complete")

  if auth.deviceCodeField.len == 0:
    return "the response carries no device_code"
  if auth.userCodeField.len == 0:
    return "the response carries no user_code"
  if auth.verificationUriField.len == 0:
    return "the response carries no verification_uri"

  let expiresIn = num(node, "expires_in")
  if expiresIn <= 0:
    return "the response carries no expires_in, so the poll would never end"
  auth.expiresAtField = nowUnix + expiresIn

  let interval = num(node, "interval")
  auth.intervalField =
    if interval <= 0: DefaultPollInterval else: int(interval)
  ""

proc classifyPollResponse*(payload: string): PollOutcome =
  ## RFC 8628 §3.5's four error codes, plus success. Anything else is
  ## `poMalformed` and stops the loop: a poll that cannot understand the answer
  ## must not keep asking.
  var node: JsonNode
  try:
    node = parseJson(payload)
  except:
    return poMalformed
  if node.kind != JObject:
    return poMalformed

  let errorNode = node{"error"}
  if errorNode.isNil or errorNode.kind != JString:
    # Success is the absence of an error AND the presence of an ID TOKEN. A
    # response with neither is malformed rather than complete — an empty JSON
    # object must never read as "signed in".
    #
    # IT IS THE `id_token` THAT DECIDES, NOT THE `access_token`. This flow
    # exists to learn who the user is, and the two answer different questions:
    # an access token authorises calls, an ID token says whose they are. A
    # client that read success from the access token would sign in to nobody
    # and then verify nothing, because there would be nothing to verify.
    func present(key: string): bool =
      let f = node{key}
      not (f.isNil or f.kind != JString or f.getStr.len == 0)

    if present("id_token"):
      return poComplete
    if present("access_token"):
      return poNoIdentity
    return poMalformed

  case errorNode.getStr
  of "authorization_pending": poPending
  of "slow_down": poSlowDown
  of "access_denied": poDenied
  of "expired_token": poExpired
  else: poMalformed

# ---------------------------------------------------------------------------
# The token response.
#
# `classifyPollResponse` says WHETHER the poll finished; this says what it
# yielded. Two passes over the same payload, deliberately, and the same split
# `parseDeviceAuthorization` already has: a classifier that also returned data
# would make every caller handle a half-filled record for the four outcomes
# that carry none.
# ---------------------------------------------------------------------------
type
  TokenGrant* = object
    ## RFC 6749 §5.1's token response as an OpenID Connect issuer returns it.
    ##
    ## Fields unexported, for the reason `DeviceAuthorization`'s are: these are
    ## not equally sensitive. The ID token is an ASSERTION — signed, audience
    ## scoped, short lived, and useless to an attacker as anything but a claim
    ## about who someone was. The refresh token is a long-lived credential that
    ## mints new ones. A type whose fields are all equally reachable invites
    ## logging the wrong one.
    idTokenField: string
    accessTokenField: string
    refreshTokenField: string
    expiresAtField: int64

func idToken*(g: TokenGrant): string = g.idTokenField
  ## The signed identity assertion. Not trusted until `session.admit` has
  ## inspected it (`token.inspectJws`: structure, key, issuer, audience and
  ## the claim rules) and checked its signature — this accessor hands over
  ## bytes, not a verdict.

func secretAccessToken*(g: TokenGrant): string = g.accessTokenField
  ## Named conspicuously, like `secretDeviceCode`, so a call site reads as
  ## handling a bearer credential. `ci/test/identity-desktop-no-credential.sh`
  ## budgets these names rather than forbidding them.

func secretRefreshToken*(g: TokenGrant): string = g.refreshTokenField
  ## The longest-lived thing this flow produces and the one worth being most
  ## careful with: it mints ID tokens without the user present.

func expiresAt*(g: TokenGrant): int64 = g.expiresAtField
  ## An ABSOLUTE deadline, converted here from `expires_in` against the clock
  ## passed in, so that nothing downstream has to remember when the exchange
  ## happened. Same conversion `parseDeviceAuthorization` does, for the same
  ## reason.

func hasRefresh*(g: TokenGrant): bool = g.refreshTokenField.len > 0
  ## Whether this grant can renew without the user. An issuer may decline to
  ## return one — `offline_access` is a scope the user can refuse — and a
  ## client that assumed one would silently stop renewing.

proc parseTokenGrant*(payload: string; nowUnix: int64;
                      grant: var TokenGrant): string =
  ## Returns an error sentence, or "" and fills `grant`.
  var node: JsonNode
  try:
    node = parseJson(payload)
  except:
    return "the token response is not valid JSON"
  if node.kind != JObject:
    return "the token response is not a JSON object"

  func str(n: JsonNode; key: string): string =
    let f = n{key}
    if f.isNil or f.kind != JString: "" else: f.getStr

  grant.idTokenField = str(node, "id_token")
  grant.accessTokenField = str(node, "access_token")
  grant.refreshTokenField = str(node, "refresh_token")

  if grant.idTokenField.len == 0:
    return "the token response carries no id_token, so nothing says who signed in"

  let f = node{"expires_in"}
  let expiresIn = if f.isNil or f.kind != JInt: 0'i64 else: f.getBiggestInt
  # ZERO IS A VALID ANSWER HERE, unlike in the device authorization response.
  # There, no `expires_in` means a poll that never ends. Here it means the
  # issuer did not say, and the ID token carries its own `exp` which is the
  # authority anyway — admission (`token.claimRuleViolation`) refuses a token
  # without one. Refusing
  # the whole grant over a missing optional field would reject a conformant
  # issuer.
  grant.expiresAtField = if expiresIn > 0: nowUnix + expiresIn else: 0
  ""

# ---------------------------------------------------------------------------
# The polling rules.
# ---------------------------------------------------------------------------
func nextInterval*(current: int; outcome: PollOutcome): int =
  ## RFC 8628 §3.5: `slow_down` increases the interval "for this and all
  ## subsequent requests" — so the increase PERSISTS, and returning to the
  ## original interval on the next `authorization_pending` would be the common
  ## implementation of this rule and the wrong one.
  if outcome != poSlowDown:
    return current
  min(current + SlowDownIncrement, MaxPollInterval)

func windowClosed*(auth: DeviceAuthorization; nowUnix: int64): bool =
  ## Our own clock, not only the server's `expired_token`. A client that polls
  ## a dead device code until the server bothers to say so is a loop with no
  ## end condition of its own.
  nowUnix >= auth.expiresAtField

func shouldKeepPolling*(outcome: PollOutcome; auth: DeviceAuthorization;
                        nowUnix: int64): bool =
  ## The only two outcomes that continue are the two RFC 8628 defines as
  ## continuations — and neither continues past the deadline.
  if windowClosed(auth, nowUnix):
    return false
  outcome in {poPending, poSlowDown}

func terminalDetail*(outcome: PollOutcome): string =
  case outcome
  of poComplete: ""
  of poDenied: "the sign-in was declined"
  of poExpired: "the code expired before it was entered"
  of poMalformed: "the authorization server sent a response this client does not understand"
  of poNoIdentity: "the authorization server issued a token but no identity; " &
    "this client is registered without the openid scope"
  of poPending, poSlowDown: ""

# ---------------------------------------------------------------------------
# THE PROBE'S ANSWER, WHICH HAS THREE VALUES AND NOT TWO.
#
# `DesktopCapability` is two booleans because that is what the DECISION needs.
# A measurement is a different thing: it can fail to happen. "No browser could
# be launched" and "we did not check" are different facts, and collapsing them
# is how the fallback stops reaching the people it exists for — default an
# unmeasured probe to "loopback works" and every headless and SSH user is
# handed a flow that cannot run, with no way to tell.
#
# So the probe answers in three values, and `paUndetermined` is FIRST in the
# enum on purpose: Nim zero-initialises, so a `CapabilityProbe` nobody filled
# in reads as *undetermined*, never as *yes*. Forgetting to probe cannot
# silently produce a working-looking answer. That is asserted, because it is a
# property of the declaration order and would be lost by an innocent-looking
# reorder.
# ---------------------------------------------------------------------------
type
  ProbeAnswer* = enum
    paUndetermined
      ## FIRST DELIBERATELY — the zero value. Not measured, or measured and
      ## inconclusive. Never treat as a yes.
    paYes
    paNo

  CapabilityProbe* = object
    ## Mirrors `DesktopCapability` field for field, and carries no more: the
    ## value of a two-field record asserted at compile time is lost if the
    ## probe grows a third input on the way in.
    loopback*: ProbeAnswer
    browser*: ProbeAnswer

  ProbeVerdict* = enum
    pvLoopback
      ## Both measured yes.
    pvDeviceGrant
      ## At least one measured NO — we know loopback cannot run.
    pvUndetermined
      ## Nothing measured no, but something was not measured. We do not know,
      ## and saying so is the whole point of this value.

func verdict*(p: CapabilityProbe): ProbeVerdict =
  ## A definite NO settles the question even when the other half is unmeasured:
  ## if the browser cannot be launched it does not matter whether loopback
  ## binds. Checking `paNo` before `paUndetermined` is what makes that true,
  ## and reversing the two would report "we do not know" about a case we do.
  if p.loopback == paNo or p.browser == paNo:
    return pvDeviceGrant
  if p.loopback == paUndetermined or p.browser == paUndetermined:
    return pvUndetermined
  pvLoopback

func verdictReason*(p: CapabilityProbe): string =
  ## What to tell the user. An undetermined verdict must name itself rather
  ## than borrow the fallback's wording, or a host we failed to measure becomes
  ## indistinguishable from one we measured and rejected.
  case p.verdict
  of pvLoopback: ""
  of pvDeviceGrant:
    if p.loopback == paNo and p.browser == paNo:
      "no loopback address could be bound and no browser could be launched"
    elif p.loopback == paNo:
      "no loopback address could be bound"
    else:
      "no browser could be launched"
  of pvUndetermined:
    if p.loopback == paUndetermined and p.browser == paUndetermined:
      "neither the loopback address nor the browser could be checked"
    elif p.loopback == paUndetermined:
      "whether a loopback address can be bound could not be checked"
    else:
      "whether a browser can be launched could not be checked"

func determinedCapability*(p: CapabilityProbe;
                           capability: var DesktopCapability): bool =
  ## THE BRIDGE, and the only one. A `DesktopCapability` — the two booleans
  ## `selectFlow` consumes — can be produced ONLY from a probe that determined
  ## both halves. An undetermined probe yields nothing and returns false, so
  ## there is no path by which "we did not check" becomes a flow.
  if p.verdict == pvUndetermined:
    return false
  capability = DesktopCapability(canBindLoopback: p.loopback == paYes,
                                 canLaunchBrowser: p.browser == paYes)
  true
