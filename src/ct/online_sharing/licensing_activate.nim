## `ct activate` against the Metacraft licensing server.
##
## The network half only. It presents the licensing session's access token
## (`identity/licensing_session.nim`) to `GET /api/v1/licences/codetracer`
## (codetracer-pm `CodeTracer-End-User-Licensing.md` §3.3.2a, "`ct activate`")
## and hands the answer, unchanged, to
## `ct-native-replay license install`. That binary decides everything about
## the licence: it verifies each candidate against the keyring it was built
## with, applies the highest sequence whose `not_before` has passed, keeps the
## licence-stream high-water mark the session check also uses, stages renewals
## and never replaces a licence in force with nothing. There is one verifier
## and one mark, and both are there (CTSS-M1).
##
## What this module owns is what the customer reads: one sentence for each
## way the fetch can end, and the exit status a script can test
## (`ActivateExit*`).

import std/[asyncdispatch, json, os, osproc, strutils, streams, times]

import nim_everywhere/http
import nim_everywhere/platform
import ../identity/[http_transport, licensing_session]
import ./remote_config

const
  LicencesPath* = "/api/v1/licences/codetracer"
  NativeReplayPathEnv* = "CODETRACER_NATIVE_REPLAY_PATH"

  ActivateExitOk* = 0          ## a licence is in force (applied or kept)
  ActivateExitFailed* = 1      ## the fetch or the install could not run
  ActivateExitNoLicence* = 2   ## the account holds no licence CodeTracer accepts
  ActivateExitSignIn* = 3      ## the sign-in must be renewed: `ct login`

type
  InstallRun* = object
    exitCode*: int
    output*: string

  Installer* = proc(answer: string; stagedOnly: bool): InstallRun
    ## Runs `ct-native-replay license install`. Injected so a test can supply
    ## the real binary, a debug build with a test keyring, or a recorded run.

  ActivateResult* = object
    exitCode*: int
    lines*: seq[string]
      ## What the customer reads, in order. Never a token.

proc day(unix: int64): string =
  if unix <= 0: "no expiry" else: fromUnix(unix).utc.format("yyyy-MM-dd")

func tierWord(tier: string): string =
  case tier
  of "pro": "CodeTracer Pro"
  of "enterprise": "CodeTracer Enterprise"
  of "free": "CodeTracer Free"
  else: "CodeTracer (" & tier & ")"

proc licenceLine(node: JsonNode): string =
  let email = node{"email"}.getStr("")
  tierWord(node{"tier"}.getStr("")) &
    (if email.len > 0: " for " & email else: "") &
    ", valid until " & day(node{"expires_at"}.getBiggestInt(0))

func refusalWord(reason: string): string =
  case reason
  of "older_issuance": "an older issuance than the licence already applied here"
  of "expired": "an expired licence"
  of "signature_invalid": "a licence whose signature does not verify"
  of "key_refused": "a licence signed with a key this CodeTracer does not trust"
  of "binding_mismatch": "a licence that is not the one it was served as"
  of "not_codetracer": "a licence for another product"
  else: "a licence CodeTracer could not read (" & reason & ")"

proc nativeReplayExecutable*(): string =
  ## `ct-native-replay`, found the way the rest of ct finds it:
  ## `$CODETRACER_NATIVE_REPLAY_PATH`, else `PATH`; "" when absent.
  result = getEnv(NativeReplayPathEnv, "")
  if result.len == 0:
    result = findExe("ct-native-replay")

proc nativeReplayInstaller*(): Installer =
  ## The production installer: `ct-native-replay license install`.
  result = proc(answer: string; stagedOnly: bool): InstallRun =
    let exe = nativeReplayExecutable()
    if exe.len == 0:
      return InstallRun(exitCode: -1, output:
        "the CodeTracer replay backend (ct-native-replay) was not found; " &
        "add it to PATH or point " & NativeReplayPathEnv & " at it")
    let args = if stagedOnly: @["license", "install", "--staged-only"]
               else: @["license", "install"]
    try:
      let p = startProcess(exe, args = args, options = {poUsePath})
      if not stagedOnly:
        p.inputStream.write(answer)
      p.inputStream.close()
      let output = p.outputStream.readAll()
      let code = p.waitForExit()
      p.close()
      InstallRun(exitCode: code, output: output)
    except CatchableError as e:
      InstallRun(exitCode: -1, output: "ct-native-replay could not be run: " & e.msg)

proc reportLines(report: JsonNode; email: string; servedStreams: int): ActivateResult =
  let outcome = report{"outcome"}.getStr("")
  let inForce = report{"in_force"}
  case outcome
  of "applied":
    result.lines.add "Licence activated: " & licenceLine(inForce) & "."
    result.exitCode = ActivateExitOk
  of "kept":
    result.lines.add "Your licence is up to date: " & licenceLine(inForce) & "."
    result.exitCode = ActivateExitOk
  of "none":
    result.exitCode = ActivateExitNoLicence
    if servedStreams == 0:
      result.lines.add "Your account" &
        (if email.len > 0: " (" & email & ")" else: "") &
        " holds no CodeTracer licence yet."
      result.lines.add "If you bought one, sign in with `ct login` using the " &
        "email address you bought it with. CodeTracer runs on the free tier meanwhile."
    else:
      result.lines.add "The licensing server offered no licence CodeTracer can use now."
  else:
    result.exitCode = ActivateExitFailed
    result.lines.add "The licence could not be installed: " &
      report{"error"}.getStr("the installer gave no reason") & "."
  for staged in report{"staged"}.getElems:
    result.lines.add "A renewal is ready and applies on " &
      day(staged{"not_before"}.getBiggestInt(0)) & "."
  for refused in report{"refused"}.getElems:
    result.lines.add "Not installed: " & refusalWord(refused{"reason"}.getStr("")) &
      " (issue " & $refused{"issue_sequence"}.getInt(0) & ")."

proc runInstaller(installer: Installer; answer: string; stagedOnly: bool;
                  email: string; servedStreams: int): ActivateResult =
  let run = installer(answer, stagedOnly)
  var report: JsonNode
  try:
    report = parseJson(run.output.strip())
  except CatchableError:
    return ActivateResult(exitCode: ActivateExitFailed, lines: @[
      "The licence could not be installed: " &
        (if run.output.strip().len > 0: run.output.strip() else: "no report")])
  if report.kind != JObject:
    return ActivateResult(exitCode: ActivateExitFailed,
      lines: @["The licence could not be installed: the installer's report is not an object."])
  reportLines(report, email, servedStreams)

proc fetchLicences(transport: HttpAsyncTransport; serverUrl, accessToken: string
                  ): Future[HttpResponse] {.async.} =
  let url = serverUrl.strip(leading = false, chars = {'/'}) & LicencesPath
  result = await transport(newRequest(hmGet, url, "", @[
    HttpHeader(name: "Authorization", value: "Bearer " & accessToken),
    HttpHeader(name: "Accept", value: "application/json")]))

func invalidTokenDetail(reply: HttpResponse): string =
  ## RFC 6750 §3: the `error_description` of `WWW-Authenticate`, which the
  ## licensing server fills with the failed check, never a claim's value.
  for h in reply.headers:
    if h.name.cmpIgnoreCase("WWW-Authenticate") == 0:
      let at = h.value.find("error_description=\"")
      if at >= 0:
        let start = at + "error_description=\"".len
        let stop = h.value.find('"', start)
        if stop > start: return h.value[start ..< stop]
  ""

proc activateFromLicensingServer*(rc: RemoteConfig; transport: HttpAsyncTransport;
                                  installer: Installer; nowUnix: int64
                                 ): Future[ActivateResult] {.async.} =
  ## The whole of `ct activate` with a licensing session. A failure to reach
  ## anything first applies a staged renewal whose time has come, so a
  ## customer offline on the day their renewal takes effect still gets it.
  let settings = rc.loadLicensingSettings()
  let email = rc.licensingEmail()
  var access = await rc.licensingAccessToken(transport, nowUnix)
  if access.outcome != aoReady:
    var r = runInstaller(installer, "", true, email, 0)
    r.lines.insert(access.message, 0)
    r.exitCode = if access.outcome == aoSignInAgain: ActivateExitSignIn
                 else: ActivateExitFailed
    return r

  var reply = await fetchLicences(transport, settings.serverUrl, access.bearerToken)
  if reply.status == 401:
    # The stored access token may have been refused for a reason a fresh one
    # does not share (a key rotation at the issuer): one renewal, one retry.
    rc.expireLicensingAccessToken()
    access = await rc.licensingAccessToken(transport, nowUnix)
    if access.outcome == aoReady:
      reply = await fetchLicences(transport, settings.serverUrl, access.bearerToken)
  if reply.status == 401:
    let detail = invalidTokenDetail(reply)
    return ActivateResult(exitCode: ActivateExitSignIn, lines: @[
      "The licensing server did not accept your sign-in" &
        (if detail.len > 0: " (" & detail & ")" else: "") &
        ". Run `ct login` to sign in again; your current licence is kept."])
  if reply.status != 200:
    var r = runInstaller(installer, "", true, email, 0)
    let why =
      if isTransportFailure(reply): "could not be reached (" & reply.body & ")"
      elif reply.status == 503: "is unavailable right now"
      else: "answered HTTP " & $reply.status
    r.lines.insert("The licensing server " & why &
      ". Your current licence is kept; try `ct activate` again later.", 0)
    r.exitCode = ActivateExitFailed
    return r

  var served = 0
  try:
    let doc = parseJson(reply.body)
    served = doc{"streams"}.getElems.len
  except CatchableError:
    return ActivateResult(exitCode: ActivateExitFailed, lines: @[
      "The licensing server's answer is not the JSON it should be; your " &
        "current licence is kept."])
  return runInstaller(installer, reply.body, false, email, served)
