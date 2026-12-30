## `ct check-license`: what licence this CodeTracer runs under.
##
## With a licensing session (`ct login` at the licensing issuer) the answer is
## LOCAL: the licensing server serves no status route (CTSS-M1, decided for
## the first sale), and the client already holds everything that decides what
## it may do: the licence file, verified by `ct-native-replay license status`,
## the renewals staged beside it, and whether the sign-in still works. Without
## one, the sharing service's license-info query as before.

import ../utilities/ct_output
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
  proc windowsIn(name: string; wanted = proc(path: string): bool =
                   path.endsWith(".ctl")): seq[LicenceWindows] =
    let dir = licence.parentDir / name
    if not dirExists(dir): return
    for kind, path in walkDir(dir):
      if kind == pcFile and wanted(path):
        let w = readWindows(path)
        if w.present: result.add w
  proc day(unix: int64): string = fromUnix(unix).utc.format("yyyy-MM-dd")
  for w in windowsIn(StagingDirName):
    result.add "Renewal:      staged, applies on " & day(w.notBefore)
  for w in windowsIn(HeldDirName, isUsableHeld):
    if w.expiresAt != 0 and w.expiresAt <= epochTime().int64: continue
    result.add "Also held:    another licence, valid until " &
      (if w.expiresAt == 0: "no expiry" else: day(w.expiresAt)) &
      ", used when the present one ends"

proc nativeStatus*(): tuple[exitCode: int, lines: seq[string]] =
  ## Runs `ct-native-replay license status`, which prints for itself. `lines`
  ## is what to say when it could not be run.
  let replay = nativeReplayExecutable()
  if replay.len == 0:
    return (1, nativePartMissingLines())
  try:
    let p = startProcess(replay, args = @["license", "status"],
                         options = {poParentStreams})
    result.exitCode = p.waitForExit()
    p.close()
  except CatchableError as e:
    result = (1, @["error: ct-native-replay could not be run (" & replay &
      "): " & e.msg.splitLines()[0]])

proc checkLicenseLocally(rc: RemoteConfig) =
  outputLine signInLine(rc)
  let licence = licencePath()
  for line in stagedLines(licence): outputLine line
  outputLine ""
  # The program writes to the same stream itself.
  stdout.flushFile()
  let status = nativeStatus()
  for line in status.lines: outputLine line
  quit(status.exitCode)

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
    outputLine "License status: " & info.licenseInfo
  except CatchableError as e:
    outputLine "error: " & e.msg
    quit(1)
