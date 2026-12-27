## `ct check-license`: what licence this CodeTracer runs under.
##
## With a licensing session (`ct login` at the licensing issuer) the answer is
## LOCAL: the licensing server serves no status route (CTSS-M1, decided for
## the first sale), and the client already holds everything that decides what
## it may do: the licence file, verified by `ct-native-replay license status`,
## the renewals staged beside it, and whether the sign-in still works. Without
## one, the sharing service's license-info query as before.

import std/[os, osproc, strutils, times]
import remote_config, api_client, licensing_activate, licence_renewal
import ../identity/licensing_session

proc signInLine*(rc: RemoteConfig): string =
  let email = rc.licensingEmail
  let who = if email.len > 0: email else: "your account"
  if rc.licensingSessionLapsed:
    "Sign-in:      lapsed for " & who & ": run `ct login` again so the licence can renew."
  else:
    "Sign-in:      " & who & " (licensing server " &
      rc.loadLicensingSettings().serverUrl & ")"

proc stagedLines*(licence: string): seq[string] =
  let dir = licence.parentDir / "license-staged"
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".ctl"):
      let w = readWindows(path)
      if w.present:
        result.add "Renewal:      staged, applies on " &
          fromUnix(w.notBefore).utc.format("yyyy-MM-dd")

proc checkLicenseLocally(rc: RemoteConfig) =
  echo signInLine(rc)
  let licence = licencePath()
  for line in stagedLines(licence): echo line
  echo ""
  let replay = nativeReplayExecutable()
  if replay.len == 0:
    echo "error: ct-native-replay was not found; it decides the licence. " &
      "Reinstall CodeTracer or set " & NativeReplayPathEnv & "."
    quit(1)
  let p = startProcess(replay, args = @["license", "status"],
                       options = {poParentStreams})
  let code = p.waitForExit()
  p.close()
  quit(code)

proc checkLicenseCommand*(remoteConfig: RemoteConfig, cliToken = "",
    cliBaseUrl = "") =
  ## Prints the licence status (header). Exits with code 1 on any error.
  if cliToken.len == 0 and cliBaseUrl.len == 0 and remoteConfig.hasLicensingSession:
    checkLicenseLocally(remoteConfig)
  try:
    let bearerToken = remoteConfig.getBearerToken(cliToken)
    let baseUrl = remoteConfig.resolveBaseRemoteUrl(cliBaseUrl)

    var client = initApiClient(baseUrl)
    defer: client.close()

    let info = client.getLicenseInfo(bearerToken)
    echo "License status: " & info.licenseInfo
  except CatchableError as e:
    echo "error: " & e.msg
    quit(1)
