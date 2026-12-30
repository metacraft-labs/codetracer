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

import ../../common/tool_lookup
import std/[asyncdispatch, json, monotimes, os, osproc, strutils, streams, times]

import nim_everywhere/http
import nim_everywhere/platform
import ../identity/[http_transport, licensing_session]
import ../utilities/display_text
import ./remote_config

const
  LicencesPath* = "/api/v1/licences/codetracer"
  NativeReplayPathEnv* = "CODETRACER_NATIVE_REPLAY_PATH"

  NothingAsked = -1            ## in place of a number of served streams

  StagedLimitMs = 10_000
  InstallLimitMs = 60_000

  ActivateExitOk* = 0          ## a licence is in force (applied or kept)
  ActivateExitFailed* = 1      ## the fetch or the install could not run
  ActivateExitNoLicence* = 2   ## the account holds no licence CodeTracer accepts
  ActivateExitSignIn* = 3      ## the sign-in must be renewed: `ct login`

type
  InstallRun* = object
    exitCode*: int
    output*: string
    missing*: bool
      ## There is no `ct-native-replay` to run.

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
  let named = getEnv(NativeReplayPathEnv, "")
  if named.len > 0: configuredTool(NativeReplayPathEnv, named)
  else: findTool("ct-native-replay")

func nativePartMissingLines*(): seq[string] =
  ## What `ct activate` and `ct check-license` say on a computer without
  ## `ct-native-replay`. It is installed separately, so reinstalling
  ## CodeTracer may not bring it. Nothing is said about the account's
  ## licence: only that program can judge one.
  @["CodeTracer needs a separate program, ct-native-replay, to check and use " &
      "your licence, and it is not installed on this computer.",
    "Install it, then run `ct activate`. If it is installed already, " &
      "add it to PATH or set " & NativeReplayPathEnv & " to its full path."]

proc nativeReplayInstaller*(stagedLimitMs = StagedLimitMs;
                            installLimitMs = InstallLimitMs): Installer =
  ## The production installer: `ct-native-replay license install`.
  result = proc(answer: string; stagedOnly: bool): InstallRun =
    let exe = nativeReplayExecutable()
    if exe.len == 0:
      return InstallRun(exitCode: -1, missing: true)
    let args = if stagedOnly: @["license", "install", "--staged-only"]
               else: @["license", "install"]
    try:
      let p = startProcess(resolvedTool(exe), args = args, options = {})
      if not stagedOnly:
        p.inputStream.write(answer)
      p.inputStream.close()
      # Bounded: the command the person asked for may be waiting for this. The
      # report is far smaller than a pipe holds, so it is read afterwards.
      # Ending an install half way is safe: the licence file is replaced whole
      # or not at all.
      let deadline = getMonoTime() + initDuration(
        milliseconds = if stagedOnly: stagedLimitMs else: installLimitMs)
      var code = p.peekExitCode()
      while code == -1 and getMonoTime() < deadline:
        sleep(10)
        code = p.peekExitCode()
      if code == -1:
        p.kill()
        # Not without limit either: a process stuck on a dead network disk
        # ends only when the disk answers.
        for _ in 1 .. 100:
          if p.peekExitCode() != -1: break
          sleep(10)
        p.close()
        return InstallRun(exitCode: -1, output:
          "ct-native-replay did not finish; try `ct activate` again")
      let output = p.outputStream.readAll()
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
    if servedStreams == NothingAsked:
      discard
    elif servedStreams == 0:
      result.lines.add "Your account" &
        (if email.len > 0: " (" & email & ")" else: "") &
        " holds no CodeTracer licence yet."
      result.lines.add "If you bought one, run `ct login` and sign in with the " &
        "account you bought it with. CodeTracer runs on the free tier meanwhile."
    else:
      result.lines.add "The licensing server offered no licence CodeTracer can use now."
  else:
    result.exitCode = ActivateExitFailed
    result.lines.add "The licence could not be installed: " &
      report{"error"}.getStr("the installer gave no reason") & "."
  for warning in report{"warnings"}.getElems:
    result.lines.add "Note: " & warning.getStr("") & "."
  for staged in report{"staged"}.getElems:
    result.lines.add "A renewal is ready and applies on " &
      day(staged{"not_before"}.getBiggestInt(0)) & "."
  for refused in report{"refused"}.getElems:
    result.lines.add "Not installed: " & refusalWord(refused{"reason"}.getStr("")) &
      " (issue " & $refused{"issue_sequence"}.getInt(0) & ")."

proc runInstaller(installer: Installer; answer: string; stagedOnly: bool;
                  email: string; servedStreams: int): ActivateResult =
  let run = installer(answer, stagedOnly)
  if run.missing:
    return ActivateResult(exitCode: ActivateExitFailed,
                          lines: nativePartMissingLines())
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

const WrongOrganizationDetail = "wrong_organization"
  ## The licensing server's refusal of a token that does not name the
  ## organisation of the user it was issued to (`licensingScopes` asks for it).

func invalidTokenDetail(reply: HttpResponse): string =
  ## RFC 6750 §3: the `error_description` of `WWW-Authenticate`.
  for h in reply.headers:
    if h.name.cmpIgnoreCase("WWW-Authenticate") == 0:
      let at = h.value.find("error_description=\"")
      if at >= 0:
        let start = at + "error_description=\"".len
        let stop = h.value.find('"', start)
        if stop > start: return h.value[start ..< stop]
  ""

proc fetchAndInstall(rc: RemoteConfig; transport: HttpAsyncTransport;
                     installer: Installer; nowUnix: int64
                    ): Future[ActivateResult] {.async.} =
  let email = rc.licensingEmail()

  proc withoutAnAnswer(message: string; exitCode: int): ActivateResult =
    ## Every way the fetch can fail ends here: what is already on this
    ## computer is applied if its time has come, and nothing is taken away.
    ## Whether the account holds a licence is not known then, so nothing is
    ## said about it.
    result = runInstaller(installer, "", true, email, NothingAsked)
    result.lines.insert(message, 0)
    result.exitCode = exitCode

  proc withoutAccess(access: AccessResult): ActivateResult =
    withoutAnAnswer(access.message,
      if access.outcome == aoUnreachable: ActivateExitFailed
      else: ActivateExitSignIn)

  var access = await rc.licensingAccessToken(transport, nowUnix)
  if access.outcome != aoReady:
    return withoutAccess(access)

  var reply = await fetchLicences(transport, access.serverUrl, access.bearerToken)
  if reply.status == 401:
    # The stored access token may have been refused for a reason a fresh one
    # does not share (a key rotation at the issuer): one renewal, one retry.
    rc.expireLicensingAccessToken()
    access = await rc.licensingAccessToken(transport, nowUnix)
    if access.outcome != aoReady:
      return withoutAccess(access)
    reply = await fetchLicences(transport, access.serverUrl, access.bearerToken)
  if reply.status == 401:
    let detail = invalidTokenDetail(reply)
    if detail == WrongOrganizationDetail and
        accessTokenNamesUserOrganisation(access.bearerToken):
      # The token names the user's organisation and the server serves no
      # licences to its users: a new sign-in with this account is refused
      # the same way, so it is neither asked for nor marked lapsed.
      return withoutAnAnswer(
        "The licensing server does not serve licences to accounts of the " &
          "organisation your CodeTracer account belongs to, so signing in " &
          "again with this account will not change that. Your current " &
          "licence is kept.",
        ActivateExitSignIn)
    if detail == WrongOrganizationDetail:
      # The token does not name the organisation of the signed-in user. A
      # sign-in made before the client asked for it holds a refresh token
      # without that scope, and a renewal keeps the scope it was granted, so
      # only a new sign-in mends it: said now, and by every later command
      # (`licensingSessionLapsed`) until one is made.
      rc.markLicensingSessionLapsed()
      return withoutAnAnswer(
        "Your CodeTracer sign-in was made before the licensing server " &
          "needed the organisation your account belongs to, and renewing " &
          "it cannot add that. Run `ct login` to sign in again; your " &
          "current licence is kept.",
        ActivateExitSignIn)
    return withoutAnAnswer(
      "The licensing server did not accept your sign-in" &
        (if detail.len > 0: " (" & displayText(detail) & ")" else: "") &
        ". Run `ct login` to sign in again; your current licence is kept.",
      ActivateExitSignIn)
  if reply.status != 200:
    if isTransportFailure(reply):
      return withoutAnAnswer("The licensing server at " & reply.body &
        ". Your current licence is kept.", ActivateExitFailed)
    let why =
      if reply.status == 503: "is unavailable right now"
      else: "answered HTTP " & $reply.status
    return withoutAnAnswer("The licensing server " & why &
      ". Your current licence is kept; try `ct activate` again later.",
      ActivateExitFailed)

  var served = 0
  try:
    let doc = parseJson(reply.body)
    if doc.kind != JObject or doc{"streams"} == nil or doc{"streams"}.kind != JArray:
      raise newException(ValueError, "no streams")
    served = doc{"streams"}.len
  except CatchableError:
    return withoutAnAnswer("The licensing server's answer is not what it " &
      "should be; your current licence is kept.", ActivateExitFailed)
  result = runInstaller(installer, reply.body, false, email, served)
  if result.exitCode == ActivateExitFailed:
    # The answer could not be installed; what is already here still can be.
    # Where the reason stops both, it is said once.
    for line in runInstaller(installer, "", true, email, served).lines:
      if line notin result.lines: result.lines.add line

proc activateFromLicensingServer*(rc: RemoteConfig; transport: HttpAsyncTransport;
                                  installer: Installer; nowUnix: int64
                                 ): Future[ActivateResult] {.async.} =
  ## The whole of `ct activate` with a licensing session. A failure to reach
  ## anything first applies a staged renewal whose time has come, so a
  ## customer offline on the day their renewal takes effect still gets it.
  ## Every line may quote a server or a licence: `displayText` cleans each.
  result = await fetchAndInstall(rc, httpsOnly(transport), installer, nowUnix)
  for line in result.lines.mitems:
    line = displayText(line, MaxLineRunes)
