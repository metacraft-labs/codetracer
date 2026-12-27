## Configuration file handler for ct-remote functionality.
##
## Manages a simple key=value configuration file at
## ``~/.config/codetracer/remote.config`` (or ``%APPDATA%\codetracer\remote.config``
## on Windows). This is the same format and location used by the C# ct-remote
## binary, ensuring seamless migration for existing users.
##
## The file stores:
## - Bearer token from OAuth login
## - Default organization slug
## - Base remote URL override

import std/[os, strutils, uri]
import ../../common/[ct_home, config_file_write]
import ../identity/licensing_defaults
import ../utilities/file_lock

const
  BearerTokenKey* = "CodeTracer-Remote-BearerToken"
  DefaultOrganizationKey* = "CodeTracer-Default-Organization"
  RemoteUrlKey* = "CodeTracer-Base-Remote-Url"
  DefaultBaseRemoteUrl* = "https://api.codetracer.com"
    ## The API origin the client talks to when nothing overrides it: every
    ## ``/api/v1/*`` call and the ``/auth/desktop`` sign-in page `ct login`
    ## opens.
  DefaultShareBaseUrl* = "https://ide.codetracer.com"
    ## The user-facing origin share links are issued on when the API base is
    ## the default one.  The link is something a person opens in a browser,
    ## so it names the product's web address, which forwards share-link and
    ## API paths to the same service.  A deployment that overrides the API
    ## base has no separate web origin, so its links are issued on that base
    ## (see ``shareBaseUrlFor``).
  ConfigFileName = "remote.config"
  LockSuffix = ".lock"
  LockWaitMs = 2_000
  LicensingIssuerKey* = "CodeTracer-Licensing-Issuer"
    ## Present once `ct login` signed in for a licence
    ## (`identity/licensing_session.nim`).

type
  RemoteConfig* = object
    configFilePath*: string

proc defaultConfigDir(): string =
  ## Returns the platform-appropriate config directory for CodeTracer.
  ## The ``CODETRACER_REMOTE_CONFIG_DIR`` env var overrides the default,
  ## which is useful for testing. Otherwise uses ``XDG_CONFIG_HOME`` on Unix
  ## or ``%APPDATA%`` on Windows, matching the C# implementation.
  let envDir = getEnv("CODETRACER_REMOTE_CONFIG_DIR", "")
  if envDir.len > 0:
    return envDir
  when defined(windows):
    # `$CODETRACER_HOME/config` relocates it with every other per-user location.
    let ctHomeConfig = ctHomeArea(chaConfig)
    if ctHomeConfig.len > 0:
      return ctHomeConfig
    result = getEnv("APPDATA", getHomeDir() / "AppData" / "Roaming") / "codetracer"
  else:
    # `ct_home`'s rule (SEC-895): `$CODETRACER_HOME/config`, else an ABSOLUTE
    # `$XDG_CONFIG_HOME`, else `~/.config`. An empty or relative value never
    # resolves the file (it holds a bearer token) against the cwd.
    result = ctConfigDir()

proc initRemoteConfig*(configFilePath = ""): RemoteConfig =
  ## Create a RemoteConfig. If ``configFilePath`` is empty, uses the
  ## platform default (``~/.config/codetracer/remote.config``).
  ## The ``CODETRACER_REMOTE_CONFIG_DIR`` env var can override the directory.
  if configFilePath.len > 0:
    result.configFilePath = configFilePath
  else:
    result.configFilePath = defaultConfigDir() / ConfigFileName

proc configDir*(config: RemoteConfig): string =
  ## Returns the directory containing the config file.
  result = parentDir(config.configFilePath)

proc configText(config: RemoteConfig): string =
  ## The file's text, "" when there is none.
  ##
  ## A write replaces the content in place, beside a journal that holds all of
  ## it (`config_file_write`). While a journal is there, the file may be half
  ## written: by a process still at it, which has the lock, or by one that
  ## died, whose write is then finished here.
  let destination = resolveConfigDestination(config.configFilePath).destination
  proc journalled(): bool =
    destination.len > 0 and fileExists(journalPath(destination))
  if not journalled():
    if not fileExists(config.configFilePath):
      return ""
    # The file holds a bearer token: owner-only, as `config_file_write` keeps it.
    discard tightenConfigFileMode(config.configFilePath)
    try: result = readFile(config.configFilePath)
    except CatchableError: result = ""
    if not journalled():
      return
  var lock = acquireFileLock(config.configFilePath & LockSuffix, LockWaitMs)
  defer: lock.release()
  let read = readConfigFile(config.configFilePath)
  result = if read.ok: read.text else: ""

proc readConfigValues*[N: static int](config: RemoteConfig,
                                      keys: array[N, string]): array[N, string] =
  ## The values of ``keys`` as they stood together at one moment; "" for a key
  ## that is not there. Key matching is case-insensitive.
  var found: array[N, bool]
  for line in config.configText().splitLines:
    let trimmed = line.strip()
    if trimmed.len == 0 or trimmed.startsWith("#"):
      continue
    let eqPos = trimmed.find('=')
    if eqPos > 0:
      for i, key in keys:
        if not found[i] and trimmed[0 ..< eqPos].cmpIgnoreCase(key) == 0:
          found[i] = true
          result[i] = trimmed[eqPos + 1 .. ^1]

proc readConfigValue*(config: RemoteConfig, key: string): string =
  ## Reads a value from the config file by key. Returns empty string
  ## if the key is not found or the file doesn't exist.
  ## Key matching is case-insensitive, consistent with the C# implementation.
  config.readConfigValues([key])[0]

proc saveConfigValues*(config: RemoteConfig,
                       values: openArray[(string, string)], overwrite = true) =
  ## Writes the pairs in ONE write, so a process that stops half way, or
  ## another one reading meanwhile, never sees some of them without the rest.
  ## ``overwrite`` false keeps a key that exists. If another process changes
  ## the file between this one's read and write, the change is kept and the
  ## write is made again on top of it.
  for (key, value) in values:
    for c in value:
      # A line break would write further keys.
      if c < ' ' or c == '\x7F':
        raise newException(ValueError,
          "the value for " & key & " contains a control character")

  # Between `ct` processes. Without the lock (a directory that takes no new
  # file) the stamp below still notices another writer.
  var lock = acquireFileLock(config.configFilePath & LockSuffix, LockWaitMs)
  defer: lock.release()

  var message = ""
  for attempt in 1 .. 10:
    let read = readConfigFile(config.configFilePath)
    if not read.ok:
      raise newException(IOError, read.message)
    var lines: seq[string]
    if read.exists and read.text.len > 0:
      lines = read.text.strip(leading = false, chars = {'\n', '\r'}).splitLines
    for (key, value) in values:
      var found = false
      for line in lines.mitems:
        let trimmed = line.strip()
        let eqPos = trimmed.find('=')
        if eqPos > 0 and trimmed[0 ..< eqPos].cmpIgnoreCase(key) == 0:
          found = true
          if overwrite:
            line = key & "=" & value
      if not found:
        lines.add(key & "=" & value)
    # In place, through any symlink (`config_file_write`): `remote.config` is
    # a configuration file the user may keep in dotfiles.
    let written = writeConfigFile(config.configFilePath,
                                  lines.join("\n") & "\n", read.stamp)
    if written.ok:
      return
    message = written.message
    if written.outcome != cwoConflict:
      break
    sleep(5 * attempt)
  raise newException(IOError, message)

proc saveConfigValue*(config: RemoteConfig, key, value: string,
                      overwrite = true) =
  ## Writes a key=value pair to the config file. If ``overwrite`` is true
  ## (default), replaces an existing key. If false, only writes if the key
  ## doesn't already exist.
  config.saveConfigValues({key: value}, overwrite)

proc resolveBaseRemoteUrl*(config: RemoteConfig, cliBaseUrl = ""): string

proc getBearerToken*(config: RemoteConfig, cliToken = ""): string =
  ## Returns the bearer token. Prefers the CLI-provided token, falls back
  ## to the stored config value. Raises ``ValueError`` if no token is available.
  result = if cliToken.len > 0: cliToken
           else: config.readConfigValue(BearerTokenKey)
  if result.len == 0:
    # Where plain `ct login` signs in for the licence, the sharing service
    # has to be named.
    let command =
      if DefaultLicensingIssuer.len > 0 or
          config.readConfigValue(LicensingIssuerKey).len > 0:
        "ct login --base-url " & config.resolveBaseRemoteUrl()
      else: "ct login"
    raise newException(ValueError,
      "No bearer token found. Please login first with: " & command)

proc resolveBaseRemoteUrl*(config: RemoteConfig, cliBaseUrl = ""): string =
  ## Returns the base remote URL. Priority:
  ## 1. CLI-provided ``--base-url``
  ## 2. Environment variable ``CODETRACER_REMOTE_BASE_URL``
  ## 3. Stored config value
  ## 4. Default (``DefaultBaseRemoteUrl``, https://api.codetracer.com)
  if cliBaseUrl.len > 0:
    return cliBaseUrl
  let envUrl = getEnv("CODETRACER_REMOTE_BASE_URL", "")
  if envUrl.len > 0:
    return envUrl
  let configUrl = config.readConfigValue(RemoteUrlKey)
  if configUrl.len > 0:
    return configUrl
  return DefaultBaseRemoteUrl

proc normalizedOrigin(url: string): string =
  ## ``scheme://host[:port]`` lower-cased, with any path or trailing slash
  ## dropped, so ``https://API.codetracer.com/`` compares equal to the
  ## default.  Returns the stripped input when it does not parse as a URL.
  let trimmed = url.strip().strip(leading = false, chars = {'/'})
  let parsed = parseUri(trimmed)
  if parsed.scheme.len == 0 or parsed.hostname.len == 0:
    return trimmed.toLowerAscii()
  result = parsed.scheme.toLowerAscii() & "://" & parsed.hostname.toLowerAscii()
  if parsed.port.len > 0:
    result &= ":" & parsed.port
  if parsed.path.strip(chars = {'/'}).len > 0:
    result &= "/" & parsed.path.strip(chars = {'/'})

proc isDefaultBaseRemoteUrl*(baseUrl: string): bool =
  ## Whether ``baseUrl`` is the default API origin, ignoring case and a
  ## trailing slash.
  normalizedOrigin(baseUrl) == normalizedOrigin(DefaultBaseRemoteUrl)

proc shareBaseUrlFor*(apiBaseUrl: string): string =
  ## The origin a share link is issued on, given the resolved API base.
  ##
  ## * The default API base issues links on ``DefaultShareBaseUrl``, the
  ##   product's web address.
  ## * Any other base — ``--base-url``, ``CODETRACER_REMOTE_BASE_URL`` or the
  ##   stored ``remote.config`` value — issues links on that same base, because
  ##   a self-hosted deployment serves the share link where it serves the API.
  if isDefaultBaseRemoteUrl(apiBaseUrl):
    DefaultShareBaseUrl
  else:
    apiBaseUrl.strip().strip(leading = false, chars = {'/'})

proc apiBaseUrlForWebOrigin*(webOrigin: string): string =
  ## The API base to use for a link that was issued on ``webOrigin`` (a share
  ## link or a collaboration invite).  The product's web address maps to the
  ## default API origin; any other origin is its own API base.
  if normalizedOrigin(webOrigin) == normalizedOrigin(DefaultShareBaseUrl):
    DefaultBaseRemoteUrl
  else:
    webOrigin.strip().strip(leading = false, chars = {'/'})

proc shareLinkFor*(apiBaseUrl, orgSlug, artifactId: string): string =
  ## ``{share base}/{orgSlug}/{artifactId}/download`` — the link a user hands
  ## to somebody else, on the origin ``shareBaseUrlFor`` picks.
  shareBaseUrlFor(apiBaseUrl) & "/" & orgSlug & "/" & artifactId & "/download"
