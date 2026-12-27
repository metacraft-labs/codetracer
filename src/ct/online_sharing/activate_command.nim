## `ct activate`: installs the licence this account holds.
##
## With a licensing session (`ct login` at the licensing issuer;
## `identity/licensing_session.nim`), it fetches from the Metacraft licensing
## server and lets `ct-native-replay license install` verify and apply the
## answer (`licensing_activate.nim`). Without one it keeps the sharing
## service's path below, which downloads a signed licence from
## `POST /api/v1/license/issue` and saves it to `license.dat`: CTSS-M1 keeps
## that path "only while no Zitadel session exists". A `--token` or
## `--base-url` given on the command line is for that path and selects it.
##
## On the sharing service's path this module does not verify the signature;
## `ct-native-replay` does, every time the licence is used.

import std/[asyncdispatch, os, strformat, times]
import remote_config, api_client, licensing_activate
import ../identity/licensing_session
import ../../common/config_file_write

const
  LicenseDatFileName = "license.dat"
  MinLicenseSize = 74

proc activateFromLicensingServerCommand*(remoteConfig: RemoteConfig) =
  ## `ct activate` with a licensing session. Exit status: `ActivateExit*`.
  let settings = remoteConfig.loadLicensingSettings()
  let outcome = waitFor activateFromLicensingServer(remoteConfig,
    newLicensingTransport(settings), nativeReplayInstaller(),
    epochTime().int64)
  for line in outcome.lines:
    echo line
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

    echo "Activating license..."
    var client = initApiClient(baseUrl)
    defer: client.close()

    let licenseBlob = client.issueLicense(bearerToken)

    if licenseBlob.len < MinLicenseSize:
      raise newException(ValueError,
        fmt"Server returned an invalid license file ({licenseBlob.len} bytes, " &
        fmt"expected at least {MinLicenseSize}).")

    # Save to the same directory as the config file.
    let licensePath = remoteConfig.configDir() / LicenseDatFileName
    # `config_file_write`: `license.dat` is often a link the user manages
    # (a secrets mount, dotfiles); the licence lands where it points, and a
    # read-only target is reported instead of being replaced.
    let written = writeConfigFile(licensePath, licenseBlob)
    if not written.ok:
      raise newException(IOError, written.message)
    echo fmt"License activated successfully."
    echo fmt"  Saved to: {licensePath}"
    echo fmt"  Size: {licenseBlob.len} bytes"
  except CatchableError as e:
    echo "error: " & e.msg
    quit(1)
