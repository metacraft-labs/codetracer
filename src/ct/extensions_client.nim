## ct/extensions_client.nim — CodeTracer Extensions Marketplace client,
## SHA-256 integrity verifier, offline `.ctext` installer, and local registry.
##
## Serves EXT-AREQ2 & EXT-AREQ3:
## - Speaks the IsoNim Extensions Marketplace API v1 (`/v1/extensions/search`,
##   `/v1/extensions/{id}`, `/v1/extensions/{id}/versions/{ver}/download`,
##   `POST /v1/extensions/publish`).
## - Verifies SHA-256 digests (and optional signatures) BEFORE extracting any
##   package bytes to disk; a single corrupted byte refuses installation cleanly.
## - Installs validated `.ctext` archives atomically into the launcher component
##   layout (`<componentsRoot>/<id>@<version>/` + `active/<id>` symlink) so
##   `discoverInstalledPlugins`, `loadPluginPackages`, `PluginHost`, and
##   `Supervisor` see installed extensions immediately.
## - Caches search and metadata responses gracefully for offline browsing.

import std/[algorithm, base64, httpclient, json, os, strutils, tables, times, uri]

import ../common/[extension_archive, extensions_config, plugin_model]
import ./launch/[component_roots, grant_store, plugin_components]

type
  ExtensionVersionInfo* = object
    version*: string
    sha256*: string
    sizeBytes*: int
    signature*: string
    publishedAt*: string
    minCoreVersion*: string
    changelog*: string
    downloadUrl*: string

  ExtensionCatalogItem* = object
    id*: string
    displayName*: string
    publisher*: string
    verifiedPublisher*: bool
    summary*: string
    category*: string
    tags*: seq[string]
    latestVersion*: string
    downloads*: int
    updatedAt*: string
    license*: string
    capabilities*: seq[string]
    iconColor*: string
    sha256*: string
    signed*: bool

  ExtensionDetail* = object
    id*: string
    displayName*: string
    publisher*: string
    verifiedPublisher*: bool
    summary*: string
    readme*: string
    category*: string
    tags*: seq[string]
    homepage*: string
    repository*: string
    license*: string
    downloads*: int
    updatedAt*: string
    latestVersion*: string
    capabilities*: seq[string]
    contributions*: seq[string]
    iconColor*: string
    versions*: seq[ExtensionVersionInfo]

  InstalledExtensionRecord* = object
    id*: string
    version*: string
    displayName*: string
    publisher*: string
    summary*: string
    readme*: string
    category*: string
    sha256*: string
    signature*: string
    source*: string ## marketplace URL or "local:<path>"
    installDir*: string
    enabled*: bool
    capabilities*: seq[string]
    contributions*: seq[string]
    installedAt*: string

  MarketplaceSearchResult* = object
    ok*: bool
    error*: string
    fromCache*: bool
    items*: seq[ExtensionCatalogItem]
    total*: int
    page*: int
    limit*: int
    categories*: seq[string]

  MarketplaceDetailResult* = object
    ok*: bool
    error*: string
    fromCache*: bool
    detail*: ExtensionDetail

  ExtensionInstallResult* = object
    ok*: bool
    error*: string
    integrityFailure*: bool
    upgradedFrom*: string
    record*: InstalledExtensionRecord

  ExtensionOpResult* = object
    ok*: bool
    error*: string
    message*: string

  ExtensionPublishResult* = object
    ok*: bool
    error*: string
    id*: string
    version*: string
    sha256*: string
    signature*: string
    downloadUrl*: string
    publisher*: string

# ---------------------------------------------------------------------------
# Path helpers
# ---------------------------------------------------------------------------

proc resolveUserRoot*(userRoot = ""): string =
  if userRoot.len > 0:
    return userRoot.strip(leading = false, chars = {'/'})
  let r = launcherUserRoot()
  if r.len > 0:
    return r
  getTempDir() / "codetracer-extensions"

proc resolveComponentsRoot*(userRoot = ""; componentsRoot = ""): string =
  if componentsRoot.len > 0:
    return componentsRoot.strip(leading = false, chars = {'/'})
  let envOverride = getEnv(componentsRootEnvVar, "")
  if envOverride.len > 0:
    return envOverride.strip(leading = false, chars = {'/'})
  resolveUserRoot(userRoot) / "components" / "v1"

proc extensionsRegistryPath*(userRoot = ""): string =
  resolveUserRoot(userRoot) / "extensions-registry.json"

proc marketplaceCacheDir*(userRoot = ""): string =
  resolveUserRoot(userRoot) / "marketplace-cache"

proc nowIsoUtc(): string =
  now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc atomicWriteFile(path, content: string) =
  createDir(path.parentDir)
  let tmp = path & ".tmp." & $getCurrentProcessId()
  writeFile(tmp, content)
  moveFile(tmp, path)

# ---------------------------------------------------------------------------
# JSON codecs
# ---------------------------------------------------------------------------

proc jsonStrSeq(node: JsonNode; key: string): seq[string] =
  let arr = node{key}
  if not arr.isNil and arr.kind == JArray:
    for elem in arr:
      if elem.kind == JString:
        result.add(elem.getStr())

proc parseCatalogItem(node: JsonNode): ExtensionCatalogItem =
  ExtensionCatalogItem(
    id: node{"id"}.getStr(""),
    displayName: node{"display_name"}.getStr(node{"id"}.getStr("")),
    publisher: node{"publisher"}.getStr(""),
    verifiedPublisher: node{"verified_publisher"}.getBool(false),
    summary: node{"summary"}.getStr(""),
    category: node{"category"}.getStr("tools"),
    tags: jsonStrSeq(node, "tags"),
    latestVersion: node{"latest_version"}.getStr(""),
    downloads: node{"downloads"}.getInt(0),
    updatedAt: node{"updated_at"}.getStr(""),
    license: node{"license"}.getStr(""),
    capabilities: jsonStrSeq(node, "capabilities"),
    iconColor: node{"icon_color"}.getStr("#4f8ef7"),
    sha256: node{"sha256"}.getStr(""),
    signed: node{"signed"}.getBool(false),
  )

proc parseVersionInfo(node: JsonNode): ExtensionVersionInfo =
  ExtensionVersionInfo(
    version: node{"version"}.getStr(""),
    sha256: node{"sha256"}.getStr(""),
    sizeBytes: node{"size_bytes"}.getInt(0),
    signature: node{"signature"}.getStr(""),
    publishedAt: node{"published_at"}.getStr(""),
    minCoreVersion: node{"min_core_version"}.getStr("0.1.0"),
    changelog: node{"changelog"}.getStr(""),
    downloadUrl: node{"download_url"}.getStr(""),
  )

proc parseDetail(node: JsonNode): ExtensionDetail =
  result = ExtensionDetail(
    id: node{"id"}.getStr(""),
    displayName: node{"display_name"}.getStr(node{"id"}.getStr("")),
    publisher: node{"publisher"}.getStr(""),
    verifiedPublisher: node{"verified_publisher"}.getBool(false),
    summary: node{"summary"}.getStr(""),
    readme: node{"readme"}.getStr(""),
    category: node{"category"}.getStr("tools"),
    tags: jsonStrSeq(node, "tags"),
    homepage: node{"homepage"}.getStr(""),
    repository: node{"repository"}.getStr(""),
    license: node{"license"}.getStr(""),
    downloads: node{"downloads"}.getInt(0),
    updatedAt: node{"updated_at"}.getStr(""),
    latestVersion: node{"latest_version"}.getStr(""),
    capabilities: jsonStrSeq(node, "capabilities"),
    contributions: jsonStrSeq(node, "contributions"),
    iconColor: node{"icon_color"}.getStr("#4f8ef7"),
  )
  let vers = node{"versions"}
  if not vers.isNil and vers.kind == JArray:
    for v in vers:
      if v.kind == JObject:
        result.versions.add(parseVersionInfo(v))

proc toJson*(r: InstalledExtensionRecord): JsonNode =
  result = %*{
    "id": r.id,
    "version": r.version,
    "display_name": r.displayName,
    "publisher": r.publisher,
    "summary": r.summary,
    "readme": r.readme,
    "category": r.category,
    "sha256": r.sha256,
    "signature": r.signature,
    "source": r.source,
    "install_dir": r.installDir,
    "enabled": r.enabled,
    "capabilities": r.capabilities,
    "contributions": r.contributions,
    "installed_at": r.installedAt,
  }

proc parseInstalledRecord(node: JsonNode): InstalledExtensionRecord =
  InstalledExtensionRecord(
    id: node{"id"}.getStr(""),
    version: node{"version"}.getStr(""),
    displayName: node{"display_name"}.getStr(node{"id"}.getStr("")),
    publisher: node{"publisher"}.getStr(""),
    summary: node{"summary"}.getStr(""),
    readme: node{"readme"}.getStr(""),
    category: node{"category"}.getStr("tools"),
    sha256: node{"sha256"}.getStr(""),
    signature: node{"signature"}.getStr(""),
    source: node{"source"}.getStr("local"),
    installDir: node{"install_dir"}.getStr(""),
    enabled: node{"enabled"}.getBool(true),
    capabilities: jsonStrSeq(node, "capabilities"),
    contributions: jsonStrSeq(node, "contributions"),
    installedAt: node{"installed_at"}.getStr(""),
  )

# ---------------------------------------------------------------------------
# Local registry & plugin-settings.json persistence
# ---------------------------------------------------------------------------

proc loadExtensionsRegistry(userRoot = ""): Table[string, InstalledExtensionRecord] =
  result = initTable[string, InstalledExtensionRecord]()
  let path = extensionsRegistryPath(userRoot)
  if not fileExists(path):
    return
  try:
    let doc = parseJson(readFile(path))
    let exts = doc{"extensions"}
    if not exts.isNil and exts.kind == JObject:
      for k, v in exts:
        if v.kind == JObject:
          var rec = parseInstalledRecord(v)
          if rec.id.len == 0:
            rec.id = k
          result[rec.id] = rec
  except CatchableError:
    discard

proc saveExtensionsRegistry(reg: Table[string, InstalledExtensionRecord]; userRoot = "") =
  var exts = newJObject()
  var keys: seq[string] = @[]
  for k in reg.keys:
    keys.add(k)
  keys.sort()
  for k in keys:
    exts[k] = toJson(reg[k])
  let doc = %*{
    "schema_version": 1,
    "extensions": exts,
  }
  atomicWriteFile(extensionsRegistryPath(userRoot), doc.pretty())

proc writePluginEnabledSetting(id: string; enabled: bool; userRoot = "") =
  let path = pluginSettingsPath(resolveUserRoot(userRoot))
  var root = newJObject()
  if fileExists(path):
    try:
      let parsed = parseJson(readFile(path))
      if parsed.kind == JObject:
        root = parsed
    except CatchableError:
      discard
  if not root.hasKey("plugins") or root["plugins"].kind != JObject:
    root["plugins"] = newJObject()
  if not root["plugins"].hasKey(id) or root["plugins"][id].kind != JObject:
    root["plugins"][id] = newJObject()
  root["plugins"][id]["enabled"] = %enabled
  atomicWriteFile(path, root.pretty())

proc removePluginSetting(id: string; userRoot = "") =
  let path = pluginSettingsPath(resolveUserRoot(userRoot))
  if not fileExists(path):
    return
  try:
    var root = parseJson(readFile(path))
    if root.kind == JObject and root.hasKey("plugins") and root["plugins"].kind == JObject:
      if root["plugins"].hasKey(id):
        root["plugins"].delete(id)
        atomicWriteFile(path, root.pretty())
  except CatchableError:
    discard

# ---------------------------------------------------------------------------
# Catalog cache helpers
# ---------------------------------------------------------------------------

proc writeCacheEntry(userRoot, cacheKey, payload: string) =
  try:
    let dir = marketplaceCacheDir(userRoot)
    createDir(dir)
    let file = dir / (sha256Hex(cacheKey) & ".json")
    let envelope = %*{
      "cached_at_unix": epochTime().int64,
      "payload": payload,
    }
    atomicWriteFile(file, $envelope)
  except CatchableError:
    discard

proc readCacheEntry(userRoot, cacheKey: string; maxAgeSeconds: int; allowStale: bool): tuple[found: bool, payload: string] =
  let file = marketplaceCacheDir(userRoot) / (sha256Hex(cacheKey) & ".json")
  if not fileExists(file):
    return (false, "")
  try:
    let env = parseJson(readFile(file))
    let cachedAt = env{"cached_at_unix"}.getBiggestInt(0)
    let age = epochTime().int64 - cachedAt
    if allowStale or (maxAgeSeconds > 0 and age <= int64(maxAgeSeconds)):
      return (true, env{"payload"}.getStr(""))
  except CatchableError:
    discard
  (false, "")

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

proc buildClient(cfg: ExtensionsConfig; timeoutMs = 15000): HttpClient =
  result = newHttpClient(timeout = timeoutMs)
  var hdrs = newHttpHeaders({
    "Accept": "application/json",
    "User-Agent": "codetracer-extensions/1.0",
  })
  if cfg.marketplaceToken.len > 0:
    hdrs["Authorization"] = "Bearer " & cfg.marketplaceToken
  result.headers = hdrs

proc extractApiError(status: string; body: string): string =
  try:
    let j = parseJson(body)
    let code = j{"code"}.getStr("")
    let msg = j{"message"}.getStr("")
    if code.len > 0 and msg.len > 0:
      return status & " (" & code & "): " & msg
    if msg.len > 0:
      return status & ": " & msg
  except CatchableError:
    discard
  status

# ---------------------------------------------------------------------------
# Marketplace Search & Detail
# ---------------------------------------------------------------------------

proc parseSearchBody(body: string): MarketplaceSearchResult =
  try:
    let j = parseJson(body)
    result.ok = true
    result.total = j{"total"}.getInt(0)
    result.page = j{"page"}.getInt(1)
    result.limit = j{"limit"}.getInt(20)
    result.categories = jsonStrSeq(j, "categories")
    let arr = j{"items"}
    if not arr.isNil and arr.kind == JArray:
      for item in arr:
        if item.kind == JObject:
          result.items.add(parseCatalogItem(item))
  except CatchableError as e:
    result = MarketplaceSearchResult(ok: false, error: "invalid marketplace search response: " & e.msg)

proc searchMarketplace*(
    cfg: ExtensionsConfig;
    query = "";
    category = "";
    sort = "downloads";
    page = 1;
    limit = 50;
    userRoot = "";
): MarketplaceSearchResult =
  let baseUrl = normalizeMarketplaceUrl(cfg.marketplaceUrl)
  if baseUrl.len == 0:
    return MarketplaceSearchResult(ok: false, error: "marketplace_url is empty")

  var params: seq[string] = @[]
  if query.len > 0:
    params.add("q=" & encodeUrl(query))
  if category.len > 0 and category != "all":
    params.add("category=" & encodeUrl(category))
  if sort.len > 0:
    params.add("sort=" & encodeUrl(sort))
  params.add("page=" & $max(1, page))
  params.add("limit=" & $clamp(limit, 1, 100))

  let url = baseUrl & "/v1/extensions/search?" & params.join("&")
  let cacheKey = "search:" & url

  if cfg.offlineMode:
    let cached = readCacheEntry(userRoot, cacheKey, cfg.cacheTtlSeconds, allowStale = true)
    if cached.found:
      result = parseSearchBody(cached.payload)
      result.fromCache = true
      return
    return MarketplaceSearchResult(ok: false, error: "offline mode enabled and no cached search results available")

  let client = buildClient(cfg)
  try:
    let resp = client.get(url)
    if resp.code != Http200:
      return MarketplaceSearchResult(ok: false, error: extractApiError(resp.status, resp.body))
    result = parseSearchBody(resp.body)
    if result.ok:
      writeCacheEntry(userRoot, cacheKey, resp.body)
  except CatchableError as e:
    let cached = readCacheEntry(userRoot, cacheKey, cfg.cacheTtlSeconds, allowStale = true)
    if cached.found:
      result = parseSearchBody(cached.payload)
      result.fromCache = true
      return
    result = MarketplaceSearchResult(ok: false, error: "marketplace unreachable (" & baseUrl & "): " & e.msg)
  finally:
    client.close()

proc fetchExtensionDetail*(
    cfg: ExtensionsConfig;
    id: string;
    userRoot = "";
): MarketplaceDetailResult =
  if not isValidExtensionId(id):
    return MarketplaceDetailResult(ok: false, error: "invalid extension id '" & id & "'")
  let baseUrl = normalizeMarketplaceUrl(cfg.marketplaceUrl)
  if baseUrl.len == 0:
    return MarketplaceDetailResult(ok: false, error: "marketplace_url is empty")

  let url = baseUrl & "/v1/extensions/" & encodeUrl(id)
  let cacheKey = "detail:" & url

  if cfg.offlineMode:
    let cached = readCacheEntry(userRoot, cacheKey, cfg.cacheTtlSeconds, allowStale = true)
    if cached.found:
      try:
        return MarketplaceDetailResult(ok: true, fromCache: true, detail: parseDetail(parseJson(cached.payload)))
      except CatchableError:
        discard
    return MarketplaceDetailResult(ok: false, error: "offline mode enabled and extension metadata is not cached")

  let client = buildClient(cfg)
  try:
    let resp = client.get(url)
    if resp.code != Http200:
      return MarketplaceDetailResult(ok: false, error: extractApiError(resp.status, resp.body))
    let parsed = parseDetail(parseJson(resp.body))
    writeCacheEntry(userRoot, cacheKey, resp.body)
    MarketplaceDetailResult(ok: true, fromCache: false, detail: parsed)
  except CatchableError as e:
    let cached = readCacheEntry(userRoot, cacheKey, cfg.cacheTtlSeconds, allowStale = true)
    if cached.found:
      try:
        return MarketplaceDetailResult(ok: true, fromCache: true, detail: parseDetail(parseJson(cached.payload)))
      except CatchableError:
        discard
    MarketplaceDetailResult(ok: false, error: "marketplace unreachable (" & baseUrl & "): " & e.msg)
  finally:
    client.close()

# ---------------------------------------------------------------------------
# Manifest extraction & installation (atomic, verified BEFORE extraction)
# ---------------------------------------------------------------------------

type
  ParsedArchiveMeta = object
    ok: bool
    error: string
    id: string
    version: string
    displayName: string
    capabilities: seq[string]
    contributions: seq[string]

proc validateManifestFromArchive(manifestText: string): ParsedArchiveMeta =
  var root: JsonNode
  try:
    root = parseJson(manifestText)
  except CatchableError as e:
    return ParsedArchiveMeta(ok: false, error: "malformed plugin.json: " & e.msg)

  if isPackageDocument(root):
    let pkgName = root{"package"}.getStr("")
    if not isValidExtensionId(pkgName):
      return ParsedArchiveMeta(ok: false, error: "invalid package id in plugin.json: '" & pkgName & "'")
    let pkg = parsePluginPackage(manifestText, "plugin.json", pkgName)
    if not pkg.isOk:
      var msgs: seq[string] = @[]
      for err in pkg.allErrors:
        msgs.add(render(err))
      return ParsedArchiveMeta(ok: false, error: "invalid plugin package manifest: " & msgs.join("; "))
    let primary = pkg.plugins[0].parsed.manifest
    var caps: seq[string] = @[]
    var contribs: seq[string] = @[]
    for pp in pkg.plugins:
      let m = pp.parsed.manifest
      for cap in m.capabilities:
        if $cap notin caps:
          caps.add($cap)
      for c in m.contributions:
        contribs.add($c.kind & ":" & c.id)
    return ParsedArchiveMeta(
      ok: true,
      id: pkgName,
      version: $primary.version,
      displayName: (if primary.displayName.len > 0: primary.displayName else: pkgName),
      capabilities: caps,
      contributions: contribs,
    )
  else:
    let parsed = parseManifest(manifestText, "plugin.json")
    if not parsed.isOk:
      var msgs: seq[string] = @[]
      for err in parsed.errors:
        msgs.add(render(err))
      return ParsedArchiveMeta(ok: false, error: "invalid plugin manifest: " & msgs.join("; "))
    let m = parsed.manifest
    if not isValidExtensionId(m.id):
      return ParsedArchiveMeta(ok: false, error: "invalid plugin id in plugin.json: '" & m.id & "'")
    var caps: seq[string] = @[]
    for cap in m.capabilities:
      caps.add($cap)
    var contribs: seq[string] = @[]
    for c in m.contributions:
      contribs.add($c.kind & ":" & c.id)
    return ParsedArchiveMeta(
      ok: true,
      id: m.id,
      version: $m.version,
      displayName: (if m.displayName.len > 0: m.displayName else: m.id),
      capabilities: caps,
      contributions: contribs,
    )

proc installExtensionFromBytes*(
    archiveBytes: openArray[byte];
    expectedSha256 = "";
    expectedId = "";
    expectedVersion = "";
    sourceUrl = "local";
    publisher = "";
    signature = "";
    readme = "";
    summary = "";
    category = "tools";
    displayName = "";
    userRoot = "";
    componentsRoot = "";
): ExtensionInstallResult =
  ## Verifies SHA-256 integrity, parses and validates `.ctext` entries and
  ## `plugin.json` in memory BEFORE writing anything to disk, then extracts
  ## atomically into `<componentsRoot>/<id>@<version>/` and updates `active/<id>`.
  let actualSha = sha256Hex(archiveBytes)
  if expectedSha256.len > 0:
    let wantSha = expectedSha256.strip().toLowerAscii()
    if not isValidSha256Hex(wantSha):
      return ExtensionInstallResult(
        ok: false,
        integrityFailure: true,
        error: "invalid expected SHA-256 digest '" & expectedSha256 & "'",
      )
    if not ctEquals(actualSha, wantSha):
      return ExtensionInstallResult(
        ok: false,
        integrityFailure: true,
        error: "SHA-256 integrity verification failed: expected " & wantSha &
               ", got " & actualSha & " (archive refused before extraction)",
      )

  let parsedArchive = parseCtextArchive(archiveBytes)
  if not parsedArchive.ok:
    return ExtensionInstallResult(ok: false, error: parsedArchive.error)

  let meta = validateManifestFromArchive(parsedArchive.manifestText)
  if not meta.ok:
    return ExtensionInstallResult(ok: false, error: meta.error)

  if expectedId.len > 0 and meta.id != expectedId:
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "archive manifest id '" & meta.id & "' does not match requested extension '" & expectedId & "'",
    )
  if expectedVersion.len > 0 and meta.version != expectedVersion:
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "archive manifest version '" & meta.version & "' does not match requested version '" & expectedVersion & "'",
    )

  let compRoot = resolveComponentsRoot(userRoot, componentsRoot)
  let targetDir = compRoot / (meta.id & "@" & meta.version)
  let stagingDir = compRoot / (".tmp-" & meta.id & "@" & meta.version & "." & $getCurrentProcessId())

  var prevReg = loadExtensionsRegistry(userRoot)
  let prevVersion = if prevReg.hasKey(meta.id): prevReg[meta.id].version else: ""

  try:
    createDir(compRoot)
    if dirExists(stagingDir):
      removeDir(stagingDir)
    createDir(stagingDir)

    for entry in parsedArchive.entries:
      let destPath = stagingDir / entry.path
      if entry.isDir:
        createDir(destPath)
      else:
        createDir(destPath.parentDir)
        writeFile(destPath, bytesToString(entry.content))

    if dirExists(targetDir):
      removeDir(targetDir)
    moveDir(stagingDir, targetDir)

    # Remove older `<id>@<oldver>` directories so lexicographic `selectVersion`
    # always resolves the newly installed version (e.g. `10.0.0` replacing `9.0.0`).
    let versionPrefix = meta.id & "@"
    let activeDirNameTarget = meta.id & "@" & meta.version
    for kind, child in walkDir(compRoot):
      if kind == pcDir:
        let base = child.lastPathPart
        if base.startsWith(versionPrefix) and base != activeDirNameTarget:
          try:
            removeDir(child)
          except CatchableError:
            discard

    # Update `<componentsRoot>/active/<id>` symlink atomically.
    let activeDir = compRoot / activeDirName
    createDir(activeDir)
    let activeLink = activeDir / meta.id
    let tmpLink = activeDir / (".tmp-" & meta.id & "." & $getCurrentProcessId())
    if symlinkExists(tmpLink) or fileExists(tmpLink):
      removeFile(tmpLink)
    createSymlink("../" & meta.id & "@" & meta.version, tmpLink)
    if symlinkExists(activeLink) or fileExists(activeLink):
      removeFile(activeLink)
    moveFile(tmpLink, activeLink)
  except CatchableError as e:
    if dirExists(stagingDir):
      try: removeDir(stagingDir) except CatchableError: discard
    return ExtensionInstallResult(ok: false, error: "failed extracting extension archive: " & e.msg)

  let effectiveReadme = if readme.len > 0: readme else: parsedArchive.readmeText
  let effectiveName = if displayName.len > 0: displayName else: meta.displayName
  let record = InstalledExtensionRecord(
    id: meta.id,
    version: meta.version,
    displayName: effectiveName,
    publisher: publisher,
    summary: summary,
    readme: effectiveReadme,
    category: category,
    sha256: actualSha,
    signature: signature,
    source: sourceUrl,
    installDir: targetDir,
    enabled: true,
    capabilities: meta.capabilities,
    contributions: meta.contributions,
    installedAt: nowIsoUtc(),
  )

  prevReg[meta.id] = record
  saveExtensionsRegistry(prevReg, userRoot)
  writePluginEnabledSetting(meta.id, true, userRoot)

  ExtensionInstallResult(
    ok: true,
    upgradedFrom: (if prevVersion.len > 0 and prevVersion != meta.version: prevVersion else: ""),
    record: record,
  )

proc installExtensionFromArchive*(
    archivePath: string;
    expectedSha256 = "";
    userRoot = "";
    componentsRoot = "";
): ExtensionInstallResult =
  if not fileExists(archivePath):
    return ExtensionInstallResult(ok: false, error: "archive not found: " & archivePath)
  var raw: string
  try:
    raw = readFile(archivePath)
  except CatchableError as e:
    return ExtensionInstallResult(ok: false, error: "could not read archive '" & archivePath & "': " & e.msg)
  installExtensionFromBytes(
    stringToBytes(raw),
    expectedSha256 = expectedSha256,
    sourceUrl = "local:" & absolutePath(archivePath),
    userRoot = userRoot,
    componentsRoot = componentsRoot,
  )

proc installExtensionFromMarketplace*(
    cfg: ExtensionsConfig;
    id: string;
    version = "";
    userRoot = "";
    componentsRoot = "";
): ExtensionInstallResult =
  if not isValidExtensionId(id):
    return ExtensionInstallResult(ok: false, error: "invalid extension id '" & id & "'")
  if version.len > 0 and not isValidExtensionVersion(version):
    return ExtensionInstallResult(ok: false, error: "invalid extension version '" & version & "'")

  let detailRes = fetchExtensionDetail(cfg, id, userRoot)
  if not detailRes.ok:
    return ExtensionInstallResult(ok: false, error: detailRes.error)

  let detail = detailRes.detail
  let targetVersion = if version.len > 0: version else: detail.latestVersion
  if targetVersion.len == 0:
    return ExtensionInstallResult(ok: false, error: "extension '" & id & "' has no published versions")

  var verInfo: ExtensionVersionInfo
  var foundVer = false
  for v in detail.versions:
    if v.version == targetVersion:
      verInfo = v
      foundVer = true
      break
  if not foundVer:
    return ExtensionInstallResult(
      ok: false,
      error: "version '" & targetVersion & "' not found for extension '" & id & "'",
    )

  if not isValidSha256Hex(verInfo.sha256):
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "marketplace catalog missing valid SHA-256 digest for " & id & "@" & targetVersion,
    )

  let baseUrl = normalizeMarketplaceUrl(cfg.marketplaceUrl)
  let downloadUrl =
    if verInfo.downloadUrl.startsWith("http://") or verInfo.downloadUrl.startsWith("https://"):
      verInfo.downloadUrl
    elif verInfo.downloadUrl.startsWith("/"):
      baseUrl & verInfo.downloadUrl
    else:
      baseUrl & "/v1/extensions/" & encodeUrl(id) & "/versions/" & encodeUrl(targetVersion) & "/download"

  let client = buildClient(cfg, timeoutMs = 30000)
  client.headers["Accept"] = "application/octet-stream"
  var rawBody: string
  var headerSha = ""
  var headerSig = ""
  try:
    let resp = client.get(downloadUrl)
    if resp.code != Http200:
      return ExtensionInstallResult(ok: false, error: extractApiError(resp.status, resp.body))
    rawBody = resp.body
    if resp.headers.hasKey("x-extension-sha256"):
      headerSha = $resp.headers["x-extension-sha256"]
    if resp.headers.hasKey("x-extension-signature"):
      headerSig = $resp.headers["x-extension-signature"]
  except CatchableError as e:
    return ExtensionInstallResult(ok: false, error: "download failed from " & downloadUrl & ": " & e.msg)
  finally:
    client.close()

  let bytes = stringToBytes(rawBody)
  let actualSha = sha256Hex(bytes)

  # Cross-check BOTH header SHA-256 (when present) and catalog SHA-256.
  if headerSha.len > 0 and not ctEquals(actualSha, headerSha.strip().toLowerAscii()):
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "SHA-256 mismatch against X-Extension-SHA256 header: expected " &
             headerSha & ", got " & actualSha & " (refused before extraction)",
    )
  if not ctEquals(actualSha, verInfo.sha256.toLowerAscii()):
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "SHA-256 mismatch against marketplace catalog: expected " &
             verInfo.sha256 & ", got " & actualSha & " (refused before extraction)",
    )

  let effectiveSig = if headerSig.len > 0: headerSig else: verInfo.signature
  if cfg.signingKey.len > 0:
    if not verifyPackageSignature(cfg.signingKey, id, targetVersion, actualSha, effectiveSig):
      return ExtensionInstallResult(
        ok: false,
        integrityFailure: true,
        error: "package signature verification failed for " & id & "@" & targetVersion,
      )
  elif not cfg.allowUnsigned and effectiveSig.len == 0:
    return ExtensionInstallResult(
      ok: false,
      integrityFailure: true,
      error: "unsigned extension refused by allow_unsigned = false policy",
    )

  installExtensionFromBytes(
    bytes,
    expectedSha256 = verInfo.sha256,
    expectedId = id,
    expectedVersion = targetVersion,
    sourceUrl = baseUrl,
    publisher = detail.publisher,
    signature = effectiveSig,
    readme = detail.readme,
    summary = detail.summary,
    category = detail.category,
    displayName = detail.displayName,
    userRoot = userRoot,
    componentsRoot = componentsRoot,
  )

# ---------------------------------------------------------------------------
# List, Update, Enable/Disable, Uninstall, Publish
# ---------------------------------------------------------------------------

proc listInstalledExtensions*(
    startDir = getCurrentDir();
    userRoot = "";
    componentsRoot = "";
): seq[InstalledExtensionRecord] =
  let reg = loadExtensionsRegistry(userRoot)
  let compRoot = resolveComponentsRoot(userRoot, componentsRoot)

  var settings = newJObject()
  try:
    let sp = pluginSettingsPath(resolveUserRoot(userRoot))
    if fileExists(sp):
      settings = parseJson(readFile(sp))
  except CatchableError:
    discard

  var merged = initTable[string, InstalledExtensionRecord]()
  for id, rec in reg:
    var r = rec
    let entry = settings{"plugins"}{id}
    if not entry.isNil and entry.hasKey("enabled"):
      r.enabled = entry{"enabled"}.getBool(r.enabled)
    # Only keep records whose install directory still exists on disk.
    if r.installDir.len == 0 or dirExists(r.installDir):
      merged[id] = r

  # Also discover any components installed directly in `compRoot` via launcher.
  if dirExists(compRoot):
    let disc = discoverPlugins(@[ComponentLevel(path: compRoot, label: "user")], @[])
    let loaded = loadPluginPackages(disc)
    for lp in loaded.packages:
      let id = lp.installed.component.name
      if not merged.hasKey(id):
        let primary = lp.package.plugins[0].parsed.manifest
        var caps: seq[string] = @[]
        var contribs: seq[string] = @[]
        for pp in lp.package.plugins:
          for cap in pp.parsed.manifest.capabilities:
            if $cap notin caps: caps.add($cap)
          for c in pp.parsed.manifest.contributions:
            contribs.add($c.kind & ":" & c.id)
        let entry = settings{"plugins"}{id}
        let enabled = entry.isNil or entry{"enabled"}.getBool(true)
        var readmeText = ""
        if fileExists(lp.installed.dir / "README.md"):
          try: readmeText = readFile(lp.installed.dir / "README.md")
          except CatchableError: discard
        merged[id] = InstalledExtensionRecord(
          id: id,
          version: lp.installed.component.version,
          displayName: (if primary.displayName.len > 0: primary.displayName else: id),
          publisher: "",
          summary: "",
          readme: readmeText,
          category: "tools",
          sha256: "",
          signature: "",
          source: "disk",
          installDir: lp.installed.dir,
          enabled: enabled,
          capabilities: caps,
          contributions: contribs,
          installedAt: "",
        )

  var keys: seq[string] = @[]
  for k in merged.keys:
    keys.add(k)
  keys.sort()
  for k in keys:
    result.add(merged[k])

proc compareSemVerStrings*(a, b: string): int =
  var va, vb: SemVer
  let okA = parseSemVer(a.split('-')[0], va)
  let okB = parseSemVer(b.split('-')[0], vb)
  if okA and okB:
    return cmpSemVer(va, vb)
  cmp(a, b)

proc updateExtensions*(
    cfg: ExtensionsConfig;
    id = "";
    userRoot = "";
    componentsRoot = "";
): seq[ExtensionInstallResult] =
  let installed = listInstalledExtensions(userRoot = userRoot, componentsRoot = componentsRoot)
  var targets: seq[InstalledExtensionRecord] = @[]
  if id.len > 0:
    for r in installed:
      if r.id == id:
        targets.add(r)
    if targets.len == 0:
      return @[ExtensionInstallResult(ok: false, error: "extension '" & id & "' is not installed")]
  else:
    targets = installed

  for r in targets:
    let detailRes = fetchExtensionDetail(cfg, r.id, userRoot)
    if not detailRes.ok:
      result.add(ExtensionInstallResult(ok: false, error: r.id & ": " & detailRes.error))
      continue
    if compareSemVerStrings(detailRes.detail.latestVersion, r.version) > 0:
      result.add(installExtensionFromMarketplace(
        cfg, r.id, detailRes.detail.latestVersion,
        userRoot = userRoot, componentsRoot = componentsRoot,
      ))
    else:
      result.add(ExtensionInstallResult(ok: true, upgradedFrom: "", record: r))

proc setExtensionEnabled*(id: string; enabled: bool; userRoot = ""): ExtensionOpResult =
  if not isValidExtensionId(id):
    return ExtensionOpResult(ok: false, error: "invalid extension id '" & id & "'")
  var reg = loadExtensionsRegistry(userRoot)
  if reg.hasKey(id):
    reg[id].enabled = enabled
    saveExtensionsRegistry(reg, userRoot)
  writePluginEnabledSetting(id, enabled, userRoot)
  ExtensionOpResult(
    ok: true,
    message: id & (if enabled: " enabled" else: " disabled"),
  )

proc uninstallExtension*(
    id: string;
    userRoot = "";
    componentsRoot = "";
): ExtensionOpResult =
  if not isValidExtensionId(id):
    return ExtensionOpResult(ok: false, error: "invalid extension id '" & id & "'")

  let compRoot = resolveComponentsRoot(userRoot, componentsRoot)
  var removedAny = false

  let activeLink = compRoot / activeDirName / id
  if symlinkExists(activeLink) or fileExists(activeLink):
    try:
      removeFile(activeLink)
      removedAny = true
    except CatchableError as e:
      return ExtensionOpResult(ok: false, error: "failed removing active symlink: " & e.msg)

  if dirExists(compRoot):
    let prefix = id & "@"
    for kind, child in walkDir(compRoot):
      if kind == pcDir and child.lastPathPart.startsWith(prefix):
        try:
          removeDir(child)
          removedAny = true
        except CatchableError as e:
          return ExtensionOpResult(ok: false, error: "failed removing " & child & ": " & e.msg)

  var reg = loadExtensionsRegistry(userRoot)
  if reg.hasKey(id):
    reg.del(id)
    saveExtensionsRegistry(reg, userRoot)
    removedAny = true
  removePluginSetting(id, userRoot)

  if not removedAny:
    return ExtensionOpResult(ok: false, error: "extension '" & id & "' is not installed")
  ExtensionOpResult(ok: true, message: "uninstalled " & id)

proc publishExtensionArchive*(
    cfg: ExtensionsConfig;
    archivePath: string;
    token = "";
    category = "tools";
    summary = "";
    readme = "";
    changelog = "";
    license = "MIT";
): ExtensionPublishResult =
  if not fileExists(archivePath):
    return ExtensionPublishResult(ok: false, error: "archive not found: " & archivePath)
  var raw: string
  try:
    raw = readFile(archivePath)
  except CatchableError as e:
    return ExtensionPublishResult(ok: false, error: "could not read archive: " & e.msg)

  let bytes = stringToBytes(raw)
  let parsedArchive = parseCtextArchive(bytes)
  if not parsedArchive.ok:
    return ExtensionPublishResult(ok: false, error: parsedArchive.error)
  let meta = validateManifestFromArchive(parsedArchive.manifestText)
  if not meta.ok:
    return ExtensionPublishResult(ok: false, error: meta.error)

  let digest = sha256Hex(bytes)
  let effectiveReadme = if readme.len > 0: readme else: parsedArchive.readmeText
  let effectiveSummary = if summary.len > 0: summary else: meta.displayName

  var effCfg = cfg
  if token.len > 0:
    effCfg.marketplaceToken = token
  let baseUrl = normalizeMarketplaceUrl(effCfg.marketplaceUrl)
  let url = baseUrl & "/v1/extensions/publish"

  let payload = %*{
    "id": meta.id,
    "version": meta.version,
    "display_name": meta.displayName,
    "summary": effectiveSummary,
    "readme": effectiveReadme,
    "category": category,
    "tags": @[category],
    "license": license,
    "homepage": "",
    "repository": "",
    "min_core_version": "0.1.0",
    "changelog": changelog,
    "capabilities": meta.capabilities,
    "contributions": meta.contributions,
    "sha256": digest,
    "archive_base64": base64.encode(raw),
  }

  let client = buildClient(effCfg, timeoutMs = 30000)
  client.headers["Content-Type"] = "application/json"
  try:
    let resp = client.post(url, body = $payload)
    if resp.code != Http201 and resp.code != Http200:
      return ExtensionPublishResult(ok: false, error: extractApiError(resp.status, resp.body))
    let j = parseJson(resp.body)
    ExtensionPublishResult(
      ok: true,
      id: j{"id"}.getStr(meta.id),
      version: j{"version"}.getStr(meta.version),
      sha256: j{"sha256"}.getStr(digest),
      signature: j{"signature"}.getStr(""),
      downloadUrl: j{"download_url"}.getStr(""),
      publisher: j{"publisher"}.getStr(""),
    )
  except CatchableError as e:
    ExtensionPublishResult(ok: false, error: "publish failed: " & e.msg)
  finally:
    client.close()
