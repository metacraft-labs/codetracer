## `ct activate` with a licensing session, against a scripted licensing
## server and issuer and a recorded installer: the request it makes, what it
## hands `ct-native-replay license install`, and the sentence and exit status
## the customer gets for each answer.
##
## The installer is recorded here because what it decides is tested where it
## runs, in ct-native-replay's own tests; this
## file holds the network half and the words. The end-to-end run with the real
## binary and servers is CTSS-M1's test_client_activates_from_the_licensing_server.
##
## Lane: `mcr-enrichment-units` (discovers `src/ct/online_sharing`).

import std/[asyncdispatch, base64, json, monotimes, os, strutils, times, unittest]
import ../../common/assertion_tally
import nim_everywhere/http
import nim_everywhere/platform
import ./remote_config
import ./[check_license_command, licensing_activate]
import ../identity/licensing_session

const ExpectedAssertions = 129
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

const
  Issuer = "https://issuer.test"
  Server = "https://licensing.test:8443"
  PlantedRefresh = "RT-PLANTED-c41d"

proc b64url(s: string): string =
  base64.encode(s, safe = true).strip(leading = false, chars = {'='})

proc discoveryDoc(): string =
  $(%*{"issuer": Issuer, "jwks_uri": Issuer & "/keys",
       "token_endpoint": Issuer & "/token",
       "authorization_endpoint": Issuer & "/authorize",
       "device_authorization_endpoint": Issuer & "/device_authorization",
       "id_token_signing_alg_values_supported": ["RS256"]})

proc tokenAnswer(access: string; refresh = ""): string =
  var doc = %*{"id_token": b64url("""{"alg":"RS256","kid":"k"}""") & "." &
                 b64url("""{"email":"fictional.buyer@example.com"}""") & ".c2ln",
               "access_token": access, "expires_in": 900}
  if refresh.len > 0: doc["refresh_token"] = %refresh
  $doc

var dirCounter = 0
proc signedInConfig(): RemoteConfig =
  inc dirCounter
  let dir = getTempDir() / ("ct-licensing-activate-test-" & $getCurrentProcessId() &
                            "-" & $dirCounter)
  createDir(dir)
  result = initRemoteConfig(dir / "remote.config")
  let fake = newFakeHttp(@[
    response(200, discoveryDoc()),
    response(200, $(%*{"device_code": "D", "user_code": "U",
                       "verification_uri": Issuer & "/device", "expires_in": 600})),
    response(200, tokenAnswer("AT-1", PlantedRefresh))])
  let err = waitFor result.deviceLogin(
    LicensingSettings(issuer: Issuer, clientId: "c", audience: "391",
                      serverUrl: Server),
    fake.asyncTransport(), proc(): int64 = 1_000,
    proc(s: int): Future[void] =
      result = newFuture[void]("noSleep")
      result.complete(),
    proc(line: string) = discard)
  doAssert err == "", err

type Recorded = ref object
  calls: seq[(string, bool)]
  report: JsonNode

proc installer(r: Recorded): Installer =
  result = proc(answer: string; stagedOnly: bool): InstallRun =
    r.calls.add (answer, stagedOnly)
    InstallRun(exitCode: 0, output: $r.report)

proc licence(sequence: int; tier = "pro"): JsonNode =
  %*{"external_license_id": "ctl-1", "issue_sequence": sequence, "tier": tier,
     "email": "fictional.buyer@example.com", "not_before": 1_798_761_600,
     "expires_at": 1_830_297_600}

const OneStream = """{"product_id":"codetracer","streams":[{"external_license_id":"ctl-1","candidates":[]}]}"""
const NoStream = """{"product_id":"codetracer","streams":[]}"""

suite "ct activate against the licensing server":
  test "it asks with the session's token and hands the answer over unchanged":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    let rec = Recorded(report: %*{"outcome": "applied", "in_force": licence(1),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck fake.requests.len == 1
    ck fake.requests[0].url == Server & LicencesPath
    ck fake.requests[0].httpMethod == hmGet
    var auth = ""
    for h in fake.requests[0].headers:
      if h.name == "Authorization": auth = h.value
    ck auth == "Bearer AT-1"
    ck rec.calls == @[(OneStream, false)]
    ck r.exitCode == ActivateExitOk
    ck r.lines[0] == "Licence activated: CodeTracer Pro for " &
      "fictional.buyer@example.com, valid until 2028-01-01."

  test "a staged renewal and a refused older issuance are both said":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
      "staged": [licence(4)],
      "refused": [{"external_license_id": "ctl-1", "issue_sequence": 2,
                   "reason": "older_issuance", "detail": ""}]})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitOk
    ck r.lines[0].startsWith("Your licence is up to date: CodeTracer Pro")
    ck r.lines[1] == "A renewal is ready and applies on 2027-01-01."
    ck r.lines[2].contains("an older issuance")
    ck r.lines[2].contains("(issue 2)")

  test "an account with no licence is told so, with its email, exit 2":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, NoStream)])
    let rec = Recorded(report: %*{"outcome": "none", "in_force": nil,
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitNoLicence
    ck r.lines[0] == "Your account (fictional.buyer@example.com) holds no " &
      "CodeTracer licence yet."
    ck r.lines[1].contains("ct login")
    ck r.lines[1].contains("the account you bought it with")
    ck r.lines[1].contains("free tier")

  test "a refused token is renewed once, then the customer is asked to sign in":
    let rc = signedInConfig()
    let refusal = response(401, "", @[HttpHeader(name: "WWW-Authenticate",
      value: "Bearer error=\"invalid_token\", error_description=\"aud does not hold the licensing audience\"")])
    let fake = newFakeHttp(@[refusal,
      response(200, discoveryDoc()), response(200, tokenAnswer("AT-2")),
      refusal])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck fake.requests.len == 4
    ck fake.requests[2].body.contains("grant_type=refresh_token")
    ck r.exitCode == ActivateExitSignIn
    ck r.lines[0].contains("did not accept your sign-in")
    ck r.lines[0].contains("aud does not hold the licensing audience")
    ck r.lines[0].contains("ct login")
    ck rec.calls == @[("", true)]            # what is here already still applies
    ck not r.lines.join("\n").contains(PlantedRefresh)

  test "a sign-in without the user's organisation asks for a new sign-in, and stays lapsed":
    # a session signed in before the client asked for the organisation: the
    # renewal keeps its old scopes, so the retry is refused the same way
    let rc = signedInConfig()
    let refusal = response(401, """{"error":"invalid_token","error_description":"wrong_organization"}""",
      @[HttpHeader(name: "WWW-Authenticate",
        value: "Bearer error=\"invalid_token\", error_description=\"wrong_organization\"")])
    let fake = newFakeHttp(@[refusal,
      response(200, discoveryDoc()), response(200, tokenAnswer("AT-2")),
      refusal])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck fake.requests.len == 4
    ck r.exitCode == ActivateExitSignIn
    ck r.lines[0].contains("Run `ct login` to sign in again")
    ck r.lines[0].contains("renewing it cannot add that")
    ck not r.lines[0].contains("wrong_organization")
    ck rec.calls == @[("", true)]            # what is here already still applies
    # every later command says so too, until the next sign-in
    ck rc.licensingSessionLapsed

  test "a token that names an organisation the server does not serve is not a lapsed sign-in":
    # the scope was granted, so signing in again cannot help: no `ct login`
    # advice, and later commands do not say the sign-in lapsed
    let rc = signedInConfig()
    let named = b64url("""{"alg":"RS256","kid":"k"}""") & "." &
      b64url("""{"urn:zitadel:iam:user:resourceowner:id":"100000000000000001"}""") &
      ".c2ln"
    let refusal = response(401, "", @[HttpHeader(name: "WWW-Authenticate",
      value: "Bearer error=\"invalid_token\", error_description=\"wrong_organization\"")])
    let fake = newFakeHttp(@[refusal,
      response(200, discoveryDoc()), response(200, tokenAnswer(named)),
      refusal])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck fake.requests.len == 4
    ck r.exitCode == ActivateExitSignIn
    ck r.lines[0].contains("does not serve licences to accounts of the organisation")
    ck not r.lines[0].contains("ct login")
    ck rec.calls == @[("", true)]            # what is here already still applies
    ck not rc.licensingSessionLapsed

  test "another refused token does not mark the sign-in lapsed":
    let rc = signedInConfig()
    let refusal = response(401, "", @[HttpHeader(name: "WWW-Authenticate",
      value: "Bearer error=\"invalid_token\", error_description=\"wrong_client\"")])
    let fake = newFakeHttp(@[refusal,
      response(200, discoveryDoc()), response(200, tokenAnswer("AT-2")),
      refusal])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitSignIn
    ck r.lines[0].contains("did not accept your sign-in (wrong_client)")
    ck not rc.licensingSessionLapsed

  test "an unavailable server keeps the licence and still applies what is staged":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(503, """{"error":"store_unavailable"}""")])
    let rec = Recorded(report: %*{"outcome": "applied", "in_force": licence(4),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitFailed
    ck r.lines[0].contains("unavailable right now")
    ck r.lines[0].contains("kept")
    ck rec.calls == @[("", true)]
    ck r.lines[1].startsWith("Licence activated")

  test "without an answer nothing is said about what the account holds":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(503, "")])
    let rec = Recorded(report: %*{"outcome": "none", "in_force": nil,
                                  "staged": [licence(2)], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitFailed
    ck r.lines.len == 2
    ck r.lines[1].startsWith("A renewal is ready")
    ck r.lines[0].contains("unavailable right now")

  test "a revoked session asks for ct login, never echoing the token":
    let rc = signedInConfig()
    rc.expireLicensingAccessToken()
    let fake = newFakeHttp(@[response(200, discoveryDoc()),
      response(400, $(%*{"error": "invalid_grant",
                         "error_description": "token " & PlantedRefresh & " revoked"}))])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitSignIn
    ck r.lines[0].contains("ct login")
    ck not r.lines.join("\n").contains(PlantedRefresh)

  test "no newer licence is never told as a loss of the one held":
    # The entitlement ended at the server: nothing served, the same licence
    # served again, the server down, an answer that is no answer.
    for (reply, exitCode) in {response(200, NoStream): ActivateExitOk,
                              response(200, OneStream): ActivateExitOk,
                              response(503, ""): ActivateExitFailed,
                              response(200, "<html>"): ActivateExitFailed,
                              response(200, "[]"): ActivateExitFailed}:
      let rc = signedInConfig()
      let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(1),
                                    "staged": [], "refused": []})
      let r = waitFor activateFromLicensingServer(rc,
        newFakeHttp(@[reply]).asyncTransport(), installer(rec), 1_100)
      ck r.exitCode == exitCode
      ck rec.calls.len == 1                  # always asked, never bypassed
      let said = r.lines.join("\n")
      ck said.contains("CodeTracer Pro for fictional.buyer@example.com, valid until 2028-01-01")
      for word in ["no CodeTracer licence", "lost", "withdrawn", "revoked", "free tier"]:
        ck not said.contains(word)

  test "after a refused token, an unreachable issuer is not a lapsed sign-in":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(401, ""), response(599, "no route")])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitFailed
    ck not rc.licensingSessionLapsed

  test "a licence is never fetched over plain http":
    let rc = signedInConfig()
    rc.saveConfigValue(LicensingServerUrlKey, "http://licensing.test")
    let fake = newFakeHttp(@[response(200, OneStream)])
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": licence(3),
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck fake.requests.len == 0
    ck r.exitCode == ActivateExitFailed
    ck r.lines[0].contains("https")

  test "what a server sends cannot control the terminal":
    let rc = signedInConfig()
    let refusal = response(401, "", @[HttpHeader(name: "WWW-Authenticate",
      value: "Bearer error_description=\"\x1b[2Jcleared\nLicence activated\"")])
    let fake = newFakeHttp(@[refusal, response(200, discoveryDoc()),
                             response(200, tokenAnswer("AT-2")), refusal])
    var held = licence(3)
    held["email"] = %"a\x1b]0;x\x07b"
    let rec = Recorded(report: %*{"outcome": "kept", "in_force": held,
                                  "staged": [], "refused": []})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.lines[0].contains("[2JclearedLicence activated")
    for line in r.lines:
      for c in line: doAssert c >= ' ' and c != '\x7F'
    ck r.lines[1].contains("a]0;xb")

  test "an installer that cannot run is reported, not taken for no licence":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    let broken: Installer = proc(answer: string; stagedOnly: bool): InstallRun =
      InstallRun(exitCode: -1, output: "ct-native-replay was not found")
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                broken, 1_100)
    ck r.exitCode == ActivateExitFailed
    ck r.lines[0].contains("ct-native-replay was not found")

  test "without ct-native-replay the customer is told once what is missing and what to do":
    # The production installer, on a computer whose PATH does not hold it.
    let path = getEnv("PATH")
    let named = getEnv(NativeReplayPathEnv)
    let empty = getTempDir() / ("ct-no-native-part-" & $getCurrentProcessId())
    createDir(empty)
    putEnv("PATH", empty)
    delEnv(NativeReplayPathEnv)
    defer:
      putEnv("PATH", path)
      if named.len > 0: putEnv(NativeReplayPathEnv, named)
      removeDir(empty)
    for answer in [OneStream, NoStream]:
      let fake = newFakeHttp(@[response(200, answer)])
      let r = waitFor activateFromLicensingServer(signedInConfig(),
        fake.asyncTransport(), nativeReplayInstaller(), 1_100)
      ck r.exitCode == ActivateExitFailed
      ck r.lines == nativePartMissingLines()
    # What went wrong before it is still said, first.
    let fake = newFakeHttp(@[response(503, "")])
    let r = waitFor activateFromLicensingServer(signedInConfig(),
      fake.asyncTransport(), nativeReplayInstaller(), 1_100)
    ck r.exitCode == ActivateExitFailed
    ck r.lines[0].contains("is unavailable right now")
    ck r.lines[1 .. ^1] == nativePartMissingLines()
    ck nativePartMissingLines()[0].contains("ct-native-replay")
    ck nativePartMissingLines()[1].contains("run `ct activate`")
    # `ct check-license` says the same, and fails.
    ck nativeStatus() == (1, nativePartMissingLines())
    # A refused sign-in keeps its own exit status and comes first.
    let refused = response(401, "", newSeq[HttpHeader]())
    let refusing = newFakeHttp(@[refused, response(200, discoveryDoc()),
                                 response(200, tokenAnswer("AT-2")), refused])
    let s = waitFor activateFromLicensingServer(signedInConfig(),
      refusing.asyncTransport(), nativeReplayInstaller(), 1_100)
    ck s.exitCode == ActivateExitSignIn
    ck s.lines[0].contains("did not accept your sign-in")
    ck s.lines[1 .. ^1] == nativePartMissingLines()

  test "a wrong path to ct-native-replay is an error of ct check-license, not a crash":
    let named = getEnv(NativeReplayPathEnv)
    let nowhere = getTempDir() / "ct-no-such-folder" / "ct-native-replay"
    putEnv(NativeReplayPathEnv, nowhere)
    defer:
      if named.len > 0: putEnv(NativeReplayPathEnv, named)
      else: delEnv(NativeReplayPathEnv)
    let status = nativeStatus()
    ck status.exitCode == 1
    ck status.lines.len == 1
    ck status.lines[0].contains("could not be run (" & nowhere & ")")

  test "a failed install is not said twice":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    let broken: Installer = proc(answer: string; stagedOnly: bool): InstallRun =
      InstallRun(exitCode: -1, output: "ct-native-replay could not be run")
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                broken, 1_100)
    ck r.lines == @["The licence could not be installed: " &
      "ct-native-replay could not be run"]

  test "an answer the installer refuses does not keep a staged renewal waiting":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    var calls: seq[bool]
    let refusing: Installer = proc(answer: string; stagedOnly: bool): InstallRun =
      calls.add stagedOnly
      if stagedOnly:
        InstallRun(exitCode: 0, output: $(%*{"outcome": "applied",
          "in_force": licence(4), "staged": [], "refused": []}))
      else:
        InstallRun(exitCode: 1, output: $(%*{"outcome": "error",
          "error": "the answer could not be read"}))
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                refusing, 1_100)
    ck calls == @[false, true]
    ck r.exitCode == ActivateExitFailed
    ck r.lines[0].contains("the answer could not be read")
    ck r.lines[^1].startsWith("Licence activated: ")

  test "a licence in place is reported as such, with what went wrong after":
    let rc = signedInConfig()
    let fake = newFakeHttp(@[response(200, OneStream)])
    let rec = Recorded(report: %*{"outcome": "applied", "in_force": licence(1),
      "staged": [], "refused": [], "warnings": ["the disk did not confirm it"]})
    let r = waitFor activateFromLicensingServer(rc, fake.asyncTransport(),
                                                installer(rec), 1_100)
    ck r.exitCode == ActivateExitOk
    ck r.lines[1] == "Note: the disk did not confirm it."

  when not defined(windows):
    test "an installer that hangs is ended, and said to have been":
      let hanging = getTempDir() / ("ct-hanging-installer-" & $getCurrentProcessId())
      writeFile(hanging, "#!/bin/sh\nexec sleep 30\n")
      setFilePermissions(hanging, {fpUserRead, fpUserWrite, fpUserExec})
      putEnv(NativeReplayPathEnv, hanging)
      let started = getMonoTime()
      let run = nativeReplayInstaller(stagedLimitMs = 300)("", true)
      ck (getMonoTime() - started).inSeconds < 20
      ck run.exitCode == -1
      ck run.output.contains("did not finish")
      # Negative control: one that ends in time is read as before.
      writeFile(hanging, "#!/bin/sh\necho '{}'\n")
      ck nativeReplayInstaller()("", true) == InstallRun(exitCode: 0, output: "{}\n")
      delEnv(NativeReplayPathEnv)
      removeFile(hanging)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
