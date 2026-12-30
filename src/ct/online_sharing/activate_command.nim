## `ct activate`: installs the licence this account holds.
##
## With a licensing session (`ct login` at the licensing issuer;
## `identity/licensing_session.nim`), it fetches from the Metacraft licensing
## server and lets `ct-native-replay license install` verify and apply the
## answer (`licensing_activate.nim`). Without one it keeps the sharing
## service's path below, which downloads a signed licence from
## `POST /api/v1/license/issue` and saves it to `licencePath()`: CTSS-M1 keeps
## that path "only while no Zitadel session exists". A `--token` or
## `--base-url` given on the command line is for that path and selects it.
##
## On the sharing service's path this module does not verify the signature;
## `ct-native-replay` does, every time the licence is used.

import ../utilities/ct_output
import std/[asyncdispatch, strformat, strutils, times]
import remote_config, api_client, licensing_activate, licence_renewal
import ../identity/licensing_session
import ../../common/config_file_write

const
  MinLicenseSize = 74

proc activateFromLicensingServerCommand*(remoteConfig: RemoteConfig) =
  ## `ct activate` with a licensing session. Exit status: `ActivateExit*`.
  let settings = remoteConfig.loadLicensingSettings()
  var outcome: ActivateResult
  try:
    outcome = waitFor activateFromLicensingServer(remoteConfig,
      newLicensingTransport(settings), nativeReplayInstaller(),
      epochTime().int64)
  except CatchableError as e:
    # An asynchronous exception's text carries its traceback after the first
    # line.
    outcome = ActivateResult(exitCode: ActivateExitFailed,
      lines: @["error: " & e.msg.splitLines()[0]])
  for line in outcome.lines:
    outputLine line
  quit(outcome.exitCode)

proc activateCommand*(remoteConfig: RemoteConfig, cliToken = "",
    cliBaseUrl = "") =
  ## `ct activate`. See the header for which path runs.
  if cliToken.len == 0 and cliBaseUrl.len == 0 and
      remoteConfig.hasLicensingSession:
    activateFromLicensingServerCommand(remoteConfig)
  try:
    let bearerToken = remoteConfig.getBearerToken(cliToken)
    let baseUrl = remoteConfig.resolveBaseRemoteUrl(cliBaseUrl)

    outputLine "Activating license..."
    var client = initApiClient(baseUrl)
    defer: client.close()

    let licenseBlob = client.issueLicense(bearerToken)

    if licenseBlob.len < MinLicenseSize:
      raise newException(ValueError,
        fmt"Server returned an invalid license file ({licenseBlob.len} bytes, " &
        fmt"expected at least {MinLicenseSize}).")

    # Where `ct-native-replay` reads it.
    let licensePath = licencePath()
    # `config_file_write`: `license.dat` is often a link the user manages
    # (a secrets mount, dotfiles); the licence lands where it points, and a
    # read-only target is reported instead of being replaced.
    let written = writeConfigFile(licensePath, licenseBlob)
    if not written.ok:
      raise newException(IOError, written.message)
    outputLine fmt"License activated successfully."
    outputLine fmt"  Saved to: {licensePath}"
    outputLine fmt"  Size: {licenseBlob.len} bytes"
  except CatchableError as e:
    outputLine "error: " & e.msg
    quit(1)
