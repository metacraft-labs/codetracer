## Where `ct ci` sends its requests, and with which token.
##
## Kept apart from `ci_commands` (which links the BPF process monitor) so that
## the rule for where the CI token may go can be used, and tested, on its own:
## `resolveBaseUrl` accepts a ``--base-url`` only for the configured service
## or one the user allowed in their own ``remote.config``
## (`remote_config.credentialBaseUrl`, the rule every command that sends
## credentials follows).

import std/[options, os]
import ../online_sharing/remote_config

proc resolveToken*(cliToken: Option[string]): string =
  ## Resolves the CI token from (in priority order):
  ## 1. CLI ``--token`` flag
  ## 2. ``CODETRACER_TOKEN`` environment variable
  ## 3. Stored bearer token from ``remote.config``
  ##
  ## Raises ``ValueError`` if no token can be found.
  if cliToken.isSome and cliToken.get.len > 0:
    return cliToken.get
  let envToken = getEnv("CODETRACER_TOKEN", "")
  if envToken.len > 0:
    return envToken
  # Fall back to the stored bearer token from login.
  let rc = initRemoteConfig()
  let stored = rc.readConfigValue(BearerTokenKey)
  if stored.len > 0:
    return stored
  raise newException(ValueError,
    "No CI token found. Set CODETRACER_TOKEN or pass --token, or login with 'ct login'.")

proc resolveBaseUrl*(cliBaseUrl: Option[string]): string =
  ## The base URL every `ct ci` request — and the CI token it carries — goes
  ## to: the configured service (``CODETRACER_REMOTE_BASE_URL``, else
  ## ``remote.config``, else the default), or a ``--base-url`` on that
  ## service's origin or on one the user allowed in their own
  ## ``remote.config`` (`remote_config.credentialBaseUrl`, the rule every
  ## command that sends credentials follows).
  ##
  ## Raises ``ValueError`` naming the refused ``--base-url`` and how to allow
  ## it, before any request is made.
  let rc = initRemoteConfig()
  rc.credentialBaseUrl("ct ci", cliBaseUrl.get(""))
