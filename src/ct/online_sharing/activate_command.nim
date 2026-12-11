## License activation command: downloads a signed CTL license blob and
## saves it to ``~/.config/codetracer/license.dat``.
##
## Replaces the C# ``ActivateFunction``. The CTL format is:
## - 4 bytes: magic ``CTL\x01``
## - 4 bytes: payload length (little-endian u32)
## - N bytes: JSON payload
## - 64 bytes: Ed25519 signature
##
## Minimum valid size is 74 bytes (4 + 4 + 2 + 64).
## The Nim side does NOT verify the signature — that's done by ct-native-replay
## (Rust) at replay time.

import std/[os, strformat]
import remote_config, api_client
import ../../common/config_file_write

const
  LicenseDatFileName = "license.dat"
  MinLicenseSize = 74

proc activateCommand*(remoteConfig: RemoteConfig, cliToken = "",
    cliBaseUrl = "") =
  ## Downloads a signed license from the server and saves it locally.
  ## Exits with code 1 on any error (a `--base-url` credentials may not be
  ## sent to, missing token, network failure, etc.).
  try:
    # Where the sign-in may be sent is settled before it is read: the
    # configured service or one the user allowed (`credentialBaseUrl`); any
    # other `--base-url` is refused here, naming it and how to allow it.
    let baseUrl = remoteConfig.credentialBaseUrl("ct activate", cliBaseUrl)
    let bearerToken = remoteConfig.getBearerToken(cliToken)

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
