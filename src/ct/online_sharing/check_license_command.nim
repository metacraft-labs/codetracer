## License info query command.
##
## Replaces the C# ``CheckLicenseFunction``. Fetches the user's license
## tier from the CI platform and prints it.

import remote_config, api_client

proc checkLicenseCommand*(remoteConfig: RemoteConfig, cliToken = "",
    cliBaseUrl = "") =
  ## Queries the server for the user's license status and prints the result.
  ## Exits with code 1 on any error (a `--base-url` credentials may not be
  ## sent to, missing token, network failure, etc.).
  try:
    # Where the sign-in may be sent is settled before it is read: the
    # configured service or one the user allowed (`credentialBaseUrl`); any
    # other `--base-url` is refused here, naming it and how to allow it.
    let baseUrl = remoteConfig.credentialBaseUrl("ct check-license", cliBaseUrl)
    let bearerToken = remoteConfig.getBearerToken(cliToken)

    var client = initApiClient(baseUrl)
    defer: client.close()

    let info = client.getLicenseInfo(bearerToken)
    echo "License status: " & info.licenseInfo
  except CatchableError as e:
    echo "error: " & e.msg
    quit(1)
