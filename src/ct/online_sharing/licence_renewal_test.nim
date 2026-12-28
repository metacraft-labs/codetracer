## The licence's background renewal and the login keep-alive, over a year on
## a test clock, against a MODEL of the issuer's refresh-token policy.
##
## The model is the one rule this file is about: the issuer refuses a refresh
## token left unused for longer than its idle limit, and rotates it on every
## use. The limit is the model's, not the client's: the client builds in no such
## number, and the test holds that it keeps the login alive without knowing it. A year of
## ordinary use still renews; 91 idle days ask for a new login, and the
## licence in force keeps running meanwhile.
##
## Lane: `mcr-enrichment-units` (discovers `src/ct/online_sharing`).

import std/[asyncdispatch, base64, json, os, strutils, tables, unittest, uri]
import ../../common/assertion_tally
import nim_everywhere/http
import nim_everywhere/[platform, async_compat]
import ./remote_config
import ./licence_renewal
import ./licensing_activate
import ../identity/licensing_session

const ExpectedAssertions = 40
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

const
  Issuer = "https://issuer.test"
  Day = 86_400'i64
  Start = 1_800_000_000'i64
  IdleLimit = 90 * Day

proc b64url(s: string): string =
  base64.encode(s, safe = true).strip(leading = false, chars = {'='})

type
  ModelIssuer = ref object
    now: int64
    lastUsed: Table[string, int64]   ## live refresh token -> last use
    serial: int
    refreshes: int
    refusals: int

proc grant(m: ModelIssuer): string =
  inc m.serial
  let refresh = "RT-MODEL-" & $m.serial
  m.lastUsed[refresh] = m.now
  $(%*{"id_token": b64url("""{"alg":"RS256","kid":"k"}""") & "." &
         b64url("""{"email":"fictional.buyer@example.com"}""") & ".c2ln",
       "access_token": "AT-MODEL-" & $m.serial, "refresh_token": refresh,
       "expires_in": 900})

proc formValue(body, key: string): string =
  for part in body.split('&'):
    let kv = part.split('=', 1)
    if kv.len == 2 and decodeUrl(kv[0]) == key: return decodeUrl(kv[1])
  ""

proc transport(m: ModelIssuer): HttpAsyncTransport =
  result = proc(request: HttpRequest): PlatformFuture[HttpResponse] =
    var reply: HttpResponse
    if request.url.endsWith("/.well-known/openid-configuration"):
      reply = response(200, $(%*{"issuer": Issuer, "jwks_uri": Issuer & "/keys",
        "token_endpoint": Issuer & "/token",
        "authorization_endpoint": Issuer & "/authorize",
        "device_authorization_endpoint": Issuer & "/device_authorization",
        "id_token_signing_alg_values_supported": ["RS256"]}))
    elif request.url.endsWith("/device_authorization"):
      reply = response(200, $(%*{"device_code": "D", "user_code": "U",
        "verification_uri": Issuer & "/device", "expires_in": 600}))
    elif request.url.endsWith("/token"):
      let kind = formValue(request.body, "grant_type")
      if kind == "refresh_token":
        let presented = formValue(request.body, "refresh_token")
        if presented notin m.lastUsed or m.now - m.lastUsed[presented] > IdleLimit:
          inc m.refusals
          reply = response(400, $(%*{"error": "invalid_grant"}))
        else:
          m.lastUsed.del presented   # rotated
          inc m.refreshes
          reply = response(200, m.grant())
      else:
        reply = response(200, m.grant())
    else:
      reply = response(404)
    newCompletedFuture(reply)

var dirCounter = 0
proc signedIn(m: ModelIssuer): RemoteConfig =
  inc dirCounter
  let dir = getTempDir() / ("ct-licence-renewal-test-" & $getCurrentProcessId() &
                            "-" & $dirCounter)
  createDir(dir)
  result = initRemoteConfig(dir / "remote.config")
  let err = waitFor result.deviceLogin(
    LicensingSettings(issuer: Issuer, clientId: "c", audience: "391",
                      serverUrl: "https://licensing.test"),
    m.transport(), proc(): int64 = m.now,
    proc(s: int): Future[void] =
      result = newFuture[void]("noSleep")
      result.complete(),
    proc(line: string) = discard)
  doAssert err == "", err

proc ctlBytes(payload: JsonNode): string =
  ## A CTL\x02 file whose windows are `payload`'s. Unsigned: the renewal only
  ## reads timing, and verification is ct-native-replay's.
  let body = $payload
  let n = body.len
  "CTL\x02" & chr(n and 0xff) & chr((n shr 8) and 0xff) & chr((n shr 16) and 0xff) &
    chr((n shr 24) and 0xff) & body & repeat('\0', 64)

proc annualLicence(rc: RemoteConfig; issuedAt: int64): string =
  ## An annual licence: renews from week 50, warns from week 51.
  result = rc.configDir / "license.dat"
  writeFile(result, ctlBytes(%*{"issued_at": issuedAt, "not_before": issuedAt,
    "renew_after": issuedAt + 350 * Day, "warn_after": issuedAt + 358 * Day,
    "expires_at": issuedAt + 365 * Day}))

proc detachedRunOf(rc: RemoteConfig; m: ModelIssuer): (Spawner, ref seq[AccessOutcome]) =
  ## What the detached `ct activate` does to the session: renew the access
  ## token through the model issuer.
  let outcomes = new(seq[AccessOutcome])
  let spawner: Spawner = proc() =
    outcomes[].add (waitFor rc.licensingAccessToken(m.transport(), m.now)).outcome
  (spawner, outcomes)

suite "the login stays alive through ordinary use":
  test "a year of daily use: the login never lapses and the licence renews":
    let m = ModelIssuer(now: Start)
    let rc = signedIn(m)
    let licence = annualLicence(rc, Start)
    let (spawn, outcomes) = detachedRunOf(rc, m)
    var renewalStarts = 0
    for day in 1 .. 365:
      m.now = Start + day * Day
      let renewalBand = m.now >= Start + 350 * Day
      if renewInBackgroundIfDue(rc, licence, m.now, spawn) and renewalBand:
        inc renewalStarts
    ck m.refusals == 0
    ck AccessOutcome.aoSignInAgain notin outcomes[]
    ck m.refreshes >= 52                     # about weekly, never forgotten
    ck m.refreshes <= 53 + 15                # and not on every command
    ck renewalStarts >= 15                   # every day of the renewal band
    ck not rc.licensingSessionLapsed
    ck lapsedLoginWarning(rc, readWindows(licence), m.now) == ""

  test "use once a month: still alive, since the idle limit is never reached":
    let m = ModelIssuer(now: Start)
    let rc = signedIn(m)
    let licence = annualLicence(rc, Start)
    let (spawn, outcomes) = detachedRunOf(rc, m)
    for month in 1 .. 12:
      m.now = Start + month * 30 * Day
      discard renewInBackgroundIfDue(rc, licence, m.now, spawn)
    ck m.refusals == 0
    ck outcomes[].len == 12
    ck AccessOutcome.aoSignInAgain notin outcomes[]

  test "89 idle days: the keep-alive still renews the login (negative control)":
    let m = ModelIssuer(now: Start)
    let rc = signedIn(m)
    let licence = annualLicence(rc, Start)
    let (spawn, outcomes) = detachedRunOf(rc, m)
    m.now = Start + 89 * Day
    ck renewInBackgroundIfDue(rc, licence, m.now, spawn)
    ck outcomes[] == @[aoReady]
    ck not rc.licensingSessionLapsed

  test "91 idle days: the next command asks for a new login, the licence runs on":
    let m = ModelIssuer(now: Start)
    let rc = signedIn(m)
    let licence = annualLicence(rc, Start)
    let (spawn, outcomes) = detachedRunOf(rc, m)
    m.now = Start + 91 * Day
    ck renewInBackgroundIfDue(rc, licence, m.now, spawn)
    ck outcomes[] == @[aoSignInAgain]
    ck rc.licensingSessionLapsed
    let warning = lapsedLoginWarning(rc, readWindows(licence), m.now)
    ck warning.contains("run `ct login` again")
    ck warning.contains("keeps working until")
    ck not warning.contains("RT-MODEL")

suite "the renewal bands":
  test "the warning names the date, inside the warning band only":
    let w = LicenceWindows(present: true, renewAfter: 100, warnAfter: 200,
                           expiresAt: 300 * Day)
    ck expiryWarning(w, 199) == ""
    ck expiryWarning(w, 200).contains("expires on 1970-10-28")
    ck expiryWarning(w, 300 * Day) == ""

  test "nothing starts without a licensing session":
    inc dirCounter
    let dir = getTempDir() / ("ct-licence-renewal-test-none-" & $getCurrentProcessId() &
                              "-" & $dirCounter)
    createDir(dir)
    let rc = initRemoteConfig(dir / "remote.config")
    var started = false
    ck not renewInBackgroundIfDue(rc, dir / "license.dat", Start,
                                  proc() = started = true)
    ck not started

suite "what is already on this computer is applied at once":
  proc recorded(calls: ref seq[(string, bool)]): Installer =
    result = proc(answer: string; stagedOnly: bool): InstallRun =
      calls[].add (answer, stagedOnly)

  test "a staged renewal at its time, without a sign-in or an hourly wait":
    let dir = getTempDir() / ("ct-licence-due-" & $getCurrentProcessId())
    createDir(dir / StagingDirName)
    let licence = dir / "license.dat"
    writeFile(licence, ctlBytes(%*{"expires_at": Start + 10 * Day}))
    writeFile(dir / StagingDirName / "a.ctl",
              ctlBytes(%*{"not_before": Start + 5 * Day, "expires_at": Start + 40 * Day}))
    let calls = new(seq[(string, bool)])
    ck not applyWhatIsHere(licence, Start + 5 * Day - 1, recorded(calls))
    ck calls[].len == 0
    ck applyWhatIsHere(licence, Start + 5 * Day, recorded(calls))
    ck applyWhatIsHere(licence, Start + 5 * Day, recorded(calls))
    ck calls[] == @[("", true), ("", true)]
    removeDir(dir)

  test "a held licence only once nothing better is in force":
    let dir = getTempDir() / ("ct-licence-held-" & $getCurrentProcessId())
    createDir(dir / HeldDirName)
    let licence = dir / "license.dat"
    writeFile(licence, ctlBytes(%*{"expires_at": Start + 10 * Day}))
    writeFile(dir / HeldDirName / "v1.ctl", ctlBytes(%*{"expires_at": Start + 40 * Day}))
    ck not heldDue(licence, Start)
    ck not stagedDue(licence, Start)         # a held licence is not a renewal
    ck heldDue(licence, Start + 10 * Day)
    # A copy its build could not verify is not one to use.
    moveFile(dir / HeldDirName / "v1.ctl", dir / HeldDirName / "unverified#ab.ctl")
    ck not heldDue(licence, Start + 10 * Day)
    moveFile(dir / HeldDirName / "unverified#ab.ctl", dir / HeldDirName / "v1.ctl")
    ck not heldDue(licence, Start + 40 * Day)
    removeDir(dir)

  test "a stamp from a clock that was ahead does not stop renewals":
    let m = ModelIssuer(now: Start)
    let rc = signedIn(m)
    let licence = annualLicence(rc, Start - 351 * Day)
    let (spawn, outcomes) = detachedRunOf(rc, m)
    ck renewInBackgroundIfDue(rc, licence, Start + 400 * Day, spawn)
    ck renewInBackgroundIfDue(rc, licence, Start, spawn)
    ck not renewInBackgroundIfDue(rc, licence, Start + 60, spawn)
    ck outcomes[].len == 2

suite "the background renewal really starts":
  when defined(posix):
    test "it runs the program ct is, not the loader the AppImage starts it with":
      # In the AppImage /proc/self/exe is the dynamic loader, and the wrapper
      # says where ct is in CODETRACER_APP_FILENAME.
      let dir = getTempDir() / ("ct-licence-spawn-" & $getCurrentProcessId())
      createDir(dir)
      let ct = dir / "ct"
      let ran = dir / "ran"
      writeFile(ct, "#!/bin/sh\necho \"$@\" > '" & ran & ".part'\nmv '" & ran &
                    ".part' '" & ran & "'\n")
      setFilePermissions(ct, {fpUserRead, fpUserWrite, fpUserExec})
      putEnv("CODETRACER_APP_FILENAME", ct)
      detachedActivate()()
      delEnv("CODETRACER_APP_FILENAME")
      for _ in 1 .. 100:
        if fileExists(ran): break
        sleep(50)
      ck fileExists(ran)
      ck fileExists(ran) and readFile(ran).strip() == "activate"
      removeDir(dir)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
