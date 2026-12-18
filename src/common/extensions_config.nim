## common/extensions_config.nim — `[extensions]` configuration loader/writer
## for `config.toml` (with `CODETRACER_MARKETPLACE_URL` env override).
##
## Serves EXT-AREQ3: allows configuring a custom or enterprise Extensions
## Marketplace URL, auth token, cache TTL, signature policy, and offline mode
## in the USER's `config.toml` (`ctConfigDir()/config.toml`),
## `$CODETRACER_CONFIG_TOML`, or an explicit `--config` path. A `config.toml`
## in or above a project directory is never read (SEC-895).

import std/[os, strutils]
import ./ct_home
import ./config_file_write

const
  DefaultMarketplaceUrl* = "https://marketplace.codetracer.com"
  DefaultCacheTtlSeconds* = 300
  MarketplaceUrlEnvVar* = "CODETRACER_MARKETPLACE_URL"
  MarketplaceTokenEnvVar* = "CODETRACER_MARKETPLACE_TOKEN"
  ConfigTomlEnvVar* = "CODETRACER_CONFIG_TOML"

type
  ExtensionsConfig* = object
    marketplaceUrl*: string
    marketplaceToken*: string
    cacheTtlSeconds*: int
    offlineMode*: bool
    allowUnsigned*: bool
    trustedPublishers*: seq[string]
    signingKey*: string
    sourcePath*: string

proc defaultExtensionsConfig*(): ExtensionsConfig =
  ExtensionsConfig(
    marketplaceUrl: DefaultMarketplaceUrl,
    marketplaceToken: "",
    cacheTtlSeconds: DefaultCacheTtlSeconds,
    offlineMode: false,
    allowUnsigned: true,
    trustedPublishers: @["metacraft-labs"],
    signingKey: "",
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
    of "allow_unsigned", "allowunsigned":
      result.allowUnsigned = (val.toLowerAscii() == "true")
    of "trusted_publishers", "trustedpublishers":
      result.trustedPublishers = parseTomlStringArray(val)
    of "signing_key", "signingkey":
      result.signingKey = unquoteTomlString(val)
    else:
      discard

proc userConfigTomlPath*(): string =
  ctConfigDir() / "config.toml"

proc findConfigToml*(): string =
  ## Resolves the `config.toml` that `[extensions]` is read from:
  ## 1. `$CODETRACER_CONFIG_TOML` when set
  ## 2. the user's config file (`$CODETRACER_HOME/config/config.toml` / XDG)
  ##
  ## It never walks up from the current directory (SEC-895): `[extensions]`
  ## decides where executable code is downloaded from, so a `config.toml`
  ## inside a cloned repository must not be able to set it.
  let envPath = getEnv(ConfigTomlEnvVar, "")
  if envPath.len > 0 and fileExists(envPath):
    return envPath
  let userPath = userConfigTomlPath()
  if fileExists(userPath):
    return userPath
  ""

proc loadExtensionsConfig*(startDir = ""; explicitPath = ""; urlOverride = ""): ExtensionsConfig =
  ## Loads `[extensions]` from the user's `config.toml` (see `findConfigToml`)
  ## or from `explicitPath`, then applies environment & CLI overrides in
  ## order: defaults < config.toml < env vars < explicit urlOverride.
  ##
  ## `startDir` is accepted for source compatibility and deliberately
  ## IGNORED: project directories are never consulted (SEC-895).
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
  var lines = @[
    "[extensions]",
    "marketplace_url = " & escapeTomlString(normalizeMarketplaceUrl(cfg.marketplaceUrl)),
    "cache_ttl_seconds = " & $cfg.cacheTtlSeconds,
    "offline_mode = " & (if cfg.offlineMode: "true" else: "false"),
    "allow_unsigned = " & (if cfg.allowUnsigned: "true" else: "false"),
    "trusted_publishers = [" & pubs.join(", ") & "]",
  ]
  if cfg.signingKey.len > 0:
    lines.add("signing_key = " & escapeTomlString(cfg.signingKey))
  lines.join("\n") & "\n"

proc saveExtensionsConfigToml*(path: string; cfg: ExtensionsConfig) =
  ## Updates or appends the `[extensions]` section in `config.toml`,
  ## preserving all other sections and comments.
  createDir(path.parentDir)
  let sectionBlock = renderExtensionsTomlSection(cfg)
  if not fileExists(path):
    writeFile(path, sectionBlock)
    return
  let existing = readFile(path)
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
  writeFile(path, outLines.join("\n") & "\n")
