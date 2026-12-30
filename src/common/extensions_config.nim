## common/extensions_config.nim — `[extensions]` configuration loader/writer
## for `config.toml` (with `CODETRACER_MARKETPLACE_URL` env override).
##
## Serves EXT-AREQ3: allows configuring a custom or enterprise Extensions
## Marketplace URL, auth token, cache TTL, pinned package-signing public keys,
## and offline mode in the USER's `config.toml` (`ctConfigDir()/config.toml`),
## `$CODETRACER_CONFIG_TOML`, or an explicit `--config` path. A `config.toml`
## in or above a project directory is never read: these settings decide where
## code is downloaded from and which keys vouch for it. `marketplace_url` must
## be https:// (http:// only on loopback).
##
## Package trust: marketplace packages are installed only when their
## Ed25519 signature verifies under one of `trusted_signing_keys`
## (`["ed25519:<64 hex>", ...]`). There is no switch that admits unsigned
## packages. The former `allow_unsigned` and `signing_key` keys are ignored;
## when present they are listed in `ignoredLegacyKeys` so callers can warn.

import std/[os, strutils, uri]
import ./ct_home
import ./config_file_write

const
  DefaultMarketplaceUrl* = "https://marketplace.codetracer.com"
  DefaultCacheTtlSeconds* = 300
  MarketplaceUrlEnvVar* = "CODETRACER_MARKETPLACE_URL"
  MarketplaceTokenEnvVar* = "CODETRACER_MARKETPLACE_TOKEN"
  ConfigTomlEnvVar* = "CODETRACER_CONFIG_TOML"

  PinnedMarketplaceSigningKeys*: seq[string] = @[]
    ## Ed25519 public keys (`ed25519:<64 hex>`) of the official marketplace,
    ## compiled into the client. Trusted keys are these PLUS the user's own
    ## `trusted_signing_keys`; with both empty, every marketplace install is
    ## refused.
    ##
    ## EMPTY ON PURPOSE: no production signing key exists yet. When ops
    ## generates the production Ed25519 key, print its public half with
    ## `extensions_marketplace_server --print-public-key --signing-key-file <key>`
    ## and add that `ed25519:...` string here.

type
  ExtensionsConfig* = object
    marketplaceUrl*: string
    marketplaceToken*: string
    cacheTtlSeconds*: int
    offlineMode*: bool
    trustedPublishers*: seq[string]  ## allowed publisher namespaces (id prefix); empty = any
    trustedSigningKeys*: seq[string] ## pinned `ed25519:<64 hex>` public keys
    ignoredLegacyKeys*: seq[string]  ## obsolete keys seen (and ignored) while parsing
    sourcePath*: string

proc defaultExtensionsConfig*(): ExtensionsConfig =
  ExtensionsConfig(
    marketplaceUrl: DefaultMarketplaceUrl,
    marketplaceToken: "",
    cacheTtlSeconds: DefaultCacheTtlSeconds,
    offlineMode: false,
    trustedPublishers: @[],
    trustedSigningKeys: @[],
    ignoredLegacyKeys: @[],
    sourcePath: "",
  )

proc stripTomlComment(line: string): string =
  var inSingle = false
  var inDouble = false
  var escaped = false
  for i, c in line:
    if escaped:
      escaped = false
      continue
    if c == '\\' and inDouble:
      escaped = true
      continue
    if c == '"' and not inSingle:
      inDouble = not inDouble
    elif c == '\'' and not inDouble:
      inSingle = not inSingle
    elif c == '#' and not inSingle and not inDouble:
      return line[0 ..< i].strip()
  line.strip()

proc unquoteTomlString(raw: string): string =
  let s = raw.strip()
  if s.len >= 2 and s[0] == '"' and s[^1] == '"':
    var outStr = newStringOfCap(s.len - 2)
    var i = 1
    while i < s.len - 1:
      if s[i] == '\\' and i + 1 < s.len - 1:
        inc i
        case s[i]
        of 'n': outStr.add('\n')
        of 'r': outStr.add('\r')
        of 't': outStr.add('\t')
        of '"': outStr.add('"')
        of '\\': outStr.add('\\')
        else: outStr.add(s[i])
      else:
        outStr.add(s[i])
      inc i
    return outStr
  if s.len >= 2 and s[0] == '\'' and s[^1] == '\'':
    return s[1 .. ^2]
  s

proc parseTomlStringArray(raw: string): seq[string] =
  let s = raw.strip()
  if s.len < 2 or s[0] != '[' or s[^1] != ']':
    return @[]
  let inner = s[1 .. ^2].strip()
  if inner.len == 0:
    return @[]
  var cur = ""
  var inDouble = false
  var inSingle = false
  for c in inner:
    if c == '"' and not inSingle:
      inDouble = not inDouble
      cur.add(c)
    elif c == '\'' and not inDouble:
      inSingle = not inSingle
      cur.add(c)
    elif c == ',' and not inDouble and not inSingle:
      let item = unquoteTomlString(cur)
      if item.len > 0:
        result.add(item)
      cur.setLen(0)
    else:
      cur.add(c)
  let tail = unquoteTomlString(cur)
  if tail.len > 0:
    result.add(tail)

proc normalizeMarketplaceUrl*(url: string): string =
  result = url.strip()
  while result.len > 0 and result[^1] == '/':
    result.setLen(result.len - 1)

proc parseExtensionsConfigToml*(tomlText: string; base = defaultExtensionsConfig()): ExtensionsConfig =
  ## Parses `[extensions]` keys from a TOML document without failing on
  ## unrelated sections so it coexists cleanly with full `config.toml` files.
  result = base
  var inExtensions = false
  for rawLine in tomlText.splitLines():
    let line = stripTomlComment(rawLine)
    if line.len == 0:
      continue
    if line[0] == '[' and line[^1] == ']':
      let section = line[1 .. ^2].strip().toLowerAscii()
      inExtensions = (section == "extensions")
      continue
    if not inExtensions:
      continue
    let eq = line.find('=')
    if eq <= 0:
      continue
    let key = line[0 ..< eq].strip().toLowerAscii()
    let val = line[eq + 1 .. ^1].strip()
    case key
    of "marketplace_url", "marketplaceurl", "url":
      let parsed = normalizeMarketplaceUrl(unquoteTomlString(val))
      if parsed.len > 0:
        result.marketplaceUrl = parsed
    of "marketplace_token", "token":
      result.marketplaceToken = unquoteTomlString(val)
    of "cache_ttl_seconds", "cachettlseconds":
      try:
        let ttl = parseInt(val)
        if ttl >= 0:
          result.cacheTtlSeconds = ttl
      except ValueError:
        discard
    of "offline_mode", "offlinemode":
      result.offlineMode = (val.toLowerAscii() == "true")
    of "trusted_publishers", "trustedpublishers":
      result.trustedPublishers = parseTomlStringArray(val)
    of "trusted_signing_keys", "trustedsigningkeys":
      result.trustedSigningKeys = parseTomlStringArray(val)
    of "allow_unsigned", "allowunsigned", "signing_key", "signingkey":
      # Obsolete: unsigned packages are never admitted and the shared HMAC
      # key is no longer a trust root. Record the key so callers can warn.
      if key notin result.ignoredLegacyKeys:
        result.ignoredLegacyKeys.add(key)
    else:
      discard

proc userConfigTomlPath*(): string =
  ctConfigDir() / "config.toml"

proc findConfigToml*(): string =
  ## Resolves the `config.toml` that `[extensions]` is read from:
  ## 1. `$CODETRACER_CONFIG_TOML` when set
  ## 2. the user's config file (`$CODETRACER_HOME/config/config.toml` / XDG)
  ##
  ## It never walks up from the current directory: `[extensions]` decides
  ## where executable code is downloaded from and which keys vouch for it, so
  ## a `config.toml` inside a cloned repository must not be able to set it.
  let envPath = getEnv(ConfigTomlEnvVar, "")
  if envPath.len > 0 and fileExists(envPath):
    return envPath
  let userPath = userConfigTomlPath()
  if fileExists(userPath):
    return userPath
  ""

proc isLoopbackHost(host: string): bool =
  let h = host.toLowerAscii()
  h in ["127.0.0.1", "::1", "[::1]", "localhost"]

proc validateMarketplaceUrl*(url: string): tuple[ok: bool, error: string] =
  ## `https://` is required; plain `http://` is accepted only for a loopback
  ## host (local development and tests).
  let u = normalizeMarketplaceUrl(url)
  if u.len == 0:
    return (false, "marketplace_url is empty")
  var parsed: Uri
  try:
    parsed = parseUri(u)
  except CatchableError:
    return (false, "marketplace_url is not a valid URL: " & u)
  let scheme = parsed.scheme.toLowerAscii()
  if parsed.hostname.len == 0 or parsed.username.len > 0 or parsed.password.len > 0:
    return (false, "marketplace_url must be an absolute https:// URL without credentials: " & u)
  if scheme == "https":
    return (true, "")
  if scheme == "http" and isLoopbackHost(parsed.hostname):
    return (true, "")
  (false, "marketplace_url must use https:// (http:// is allowed only for 127.0.0.1, ::1 or localhost): " & u)

proc loadExtensionsConfig*(startDir = ""; explicitPath = ""; urlOverride = ""): ExtensionsConfig =
  ## Loads `[extensions]` from the user's `config.toml` (see `findConfigToml`)
  ## or from `explicitPath`, then applies environment & CLI overrides in
  ## order: defaults < config.toml < env vars < explicit urlOverride.
  ##
  ## `startDir` is accepted for source compatibility and deliberately
  ## IGNORED: project directories are never consulted.
  discard startDir
  result = defaultExtensionsConfig()
  let path =
    if explicitPath.len > 0: explicitPath
    else: findConfigToml()
  if path.len > 0 and fileExists(path):
    # The user's file can hold the marketplace token: a file other users can
    # read is made 0600 (SEC-895). A path given explicitly is left alone.
    if explicitPath.len == 0:
      discard tightenConfigFileMode(path)
    try:
      result = parseExtensionsConfigToml(readFile(path), result)
      result.sourcePath = path
    except CatchableError:
      discard

  let envUrl = normalizeMarketplaceUrl(getEnv(MarketplaceUrlEnvVar, ""))
  if envUrl.len > 0:
    result.marketplaceUrl = envUrl
  let envTok = getEnv(MarketplaceTokenEnvVar, "")
  if envTok.len > 0:
    result.marketplaceToken = envTok

  let cliUrl = normalizeMarketplaceUrl(urlOverride)
  if cliUrl.len > 0:
    result.marketplaceUrl = cliUrl

proc escapeTomlString(s: string): string =
  result = "\""
  for c in s:
    case c
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    else: result.add(c)
  result.add("\"")

proc renderExtensionsTomlSection*(cfg: ExtensionsConfig): string =
  var pubs: seq[string] = @[]
  for p in cfg.trustedPublishers:
    pubs.add(escapeTomlString(p))
  var keys: seq[string] = @[]
  for k in cfg.trustedSigningKeys:
    keys.add(escapeTomlString(k))
  let lines = @[
    "[extensions]",
    "marketplace_url = " & escapeTomlString(normalizeMarketplaceUrl(cfg.marketplaceUrl)),
    "cache_ttl_seconds = " & $cfg.cacheTtlSeconds,
    "offline_mode = " & (if cfg.offlineMode: "true" else: "false"),
    "trusted_publishers = [" & pubs.join(", ") & "]",
    "trusted_signing_keys = [" & keys.join(", ") & "]",
  ]
  lines.join("\n") & "\n"

proc saveExtensionsConfigToml*(path: string; cfg: ExtensionsConfig) =
  ## Updates or appends the `[extensions]` section in `config.toml`,
  ## preserving all other sections and comments. Read and written through
  ## `config_file_write`, in place through any symlink a user keeps the file
  ## behind (dotfiles), and refused if the file changed on disk in between.
  ## Raises `IOError` when the file cannot be read or written.
  let sectionBlock = renderExtensionsTomlSection(cfg)
  let current = readConfigFile(path)
  if not current.ok:
    raise newException(IOError, current.message)
  if not current.exists:
    let created = writeConfigFile(path, sectionBlock, current.stamp)
    if not created.ok:
      raise newException(IOError, created.message)
    return
  let existing = current.text
  var outLines: seq[string] = @[]
  var inExt = false
  var replaced = false
  for line in existing.splitLines():
    let trimmed = stripTomlComment(line)
    if trimmed.len > 0 and trimmed[0] == '[' and trimmed[^1] == ']':
      let secName = trimmed[1 .. ^2].strip().toLowerAscii()
      if secName == "extensions":
        inExt = true
        if not replaced:
          outLines.add(sectionBlock.strip(leading = false, chars = {'\n'}))
          replaced = true
        continue
      else:
        inExt = false
    if not inExt:
      outLines.add(line)
  if not replaced:
    if outLines.len > 0 and outLines[^1].len > 0:
      outLines.add("")
    outLines.add(sectionBlock.strip(leading = false, chars = {'\n'}))
  let written = writeConfigFile(path, outLines.join("\n") & "\n", current.stamp)
  if not written.ok:
    raise newException(IOError, written.message)
