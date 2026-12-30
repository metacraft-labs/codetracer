## `mcl login` credential and profile loader for `ct ci` and CodeTracer CI panel.
##
## Authentication for interactive CodeTracer CI inspection and management
## relies strictly on `mcl auth login` CLI credentials stored under the
## `com.metacraft-labs.mcl` credential schema (matching `metacraft-cli`),
## without introducing a second login flow.
##
## Resolution precedence (highest first):
##   1. Explicit runner token (`--token` / `CODETRACER_TOKEN`) when
##      `allowRunnerToken` is true (pipeline producer steps such as
##      `ct ci start`, `exec`, `finish`, `run`, `log`, `attach`).
##   2. `MCL_TOKEN` environment variable (OIDC JWT or `mcl_pat_*`).
##   3. `MCL_TOKEN_FILE` environment variable (JSON `{access_token, ...}` or bare token).
##   4. `mcl` OS credential store item (`service="com.metacraft-labs.mcl"`,
##      `account=<active-profile>`), read via:
##      - Linux/BSD: `dlopen("libsecret-1.so.0" | "libsecret-1.so")`
##      - macOS: Security.framework `SecItemCopyMatching`
##      - Windows: `advapi32.dll` `CredReadW`
##      - Test fixture mode: `MCL_CREDENTIAL_STORE=plaintext-file` reads
##        `$XDG_CONFIG_HOME/mcl/credentials.json` (read-only; never writes plaintext).

import std/[asyncdispatch, json, options, os, strutils, tables, times]
import ../identity/[http_transport, oidc]
import ../online_sharing/remote_config

when defined(linux) or defined(bsd):
  import std/dynlib
elif defined(windows):
  import std/widestrs

const
  MclCredentialSchemaName* = "com.metacraft-labs.mcl"
  DefaultCiBaseUrl* = "https://api.codetracer.com"
  MclLoginRemedy* = "Run 'mcl auth login' to authenticate with CodeTracer CI."

type
  MclAuthSource* = enum
    masNone = "none"
    masMclEnv = "mcl-env"
    masMclTokenFile = "mcl-token-file"
    masMclKeyring = "mcl-keyring"
    masMclPlaintextFixture = "mcl-plaintext-fixture"
    masRemoteConfig = "remote-config"
    masCiRunnerToken = "ci-runner-token"

  MclProfileConfig* = object
    profileName*: string
    configPath*: string
    apiUrl*: string
    org*: string
    issuer*: string
    subject*: string

  MclAuthResolution* = object
    authenticated*: bool
    token*: string
    source*: MclAuthSource
    profile*: string
    baseUrl*: string
    org*: string
    subject*: string
    endpoint*: string
    expiresAt*: int64
    expired*: bool
    error*: string
    remedy*: string

# ---------------------------------------------------------------------------
# Platform OS credential store read-only bindings (matching metacraft-cli)
# ---------------------------------------------------------------------------

when defined(linux) or defined(bsd):
  type
    SecretSchemaAttribute = object
      name: cstring
      attrType: cint

    SecretSchema = object
      name: cstring
      flags: cint
      attributes: array[32, SecretSchemaAttribute]
      reserved: cint
      reserved1, reserved2, reserved3, reserved4: pointer
      reserved5, reserved6, reserved7: pointer

    GError = object
      domain: uint32
      code: cint
      message: cstring

    LookupSyncProc = proc(schema: ptr SecretSchema, cancellable: pointer,
                          error: ptr ptr GError): cstring {.cdecl, varargs, gcsafe, raises: [].}
    FreeProc = proc(p: pointer) {.cdecl, gcsafe, raises: [].}

  proc lookupLibsecret(account: string): tuple[found: Option[string], err: string] =
    var h: LibHandle = nil
    for cand in ["libsecret-1.so.0", "libsecret-1.so"]:
      h = loadLib(cand)
      if h != nil:
        break
    if h == nil:
      return (none(string), "libsecret not available")
    let lookupSym = symAddr(h, "secret_password_lookup_sync")
    let freeSym = symAddr(h, "secret_password_free")
    if lookupSym == nil or freeSym == nil:
      return (none(string), "libsecret missing password lookup symbol")
    let lookupFn = cast[LookupSyncProc](lookupSym)
    let freeFn = cast[FreeProc](freeSym)

    var errFree: FreeProc = nil
    for gcand in ["libglib-2.0.so.0", "libglib-2.0.so"]:
      let gh = loadLib(gcand)
      if gh != nil:
        let ef = symAddr(gh, "g_error_free")
        if ef != nil:
          errFree = cast[FreeProc](ef)
        break

    var schema: SecretSchema
    schema.name = cstring(MclCredentialSchemaName)
    schema.flags = cint(0)
    schema.attributes[0].name = cstring("service")
    schema.attributes[0].attrType = cint(0)
    schema.attributes[1].name = cstring("account")
    schema.attributes[1].attrType = cint(0)

    var gerr: ptr GError = nil
    let raw = lookupFn(
      addr schema,
      nil,
      addr gerr,
      cstring("service"), cstring(MclCredentialSchemaName),
      cstring("account"), cstring(account),
      nil,
    )
    if gerr != nil:
      let msg = if gerr.message != nil: $gerr.message else: "libsecret lookup error"
      if errFree != nil:
        errFree(gerr)
      return (none(string), msg)
    if raw == nil:
      return (none(string), "")
    let secret = $raw
    freeFn(cast[pointer](raw))
    return (some(secret), "")

elif defined(macosx):
  {.passL: "-framework Security -framework CoreFoundation".}
  type
    CFTypeRef = pointer
    CFAllocatorRef = pointer
    CFStringRef = pointer
    CFDataRef = pointer
    CFDictionaryRef = pointer
    CFMutableDictionaryRef = pointer
    CFIndex = clong
    CFStringEncoding = uint32
    OSStatus = int32

  const
    kCFStringEncodingUTF8 = CFStringEncoding(0x08000100)
    errSecSuccess = OSStatus(0)
    errSecItemNotFound = OSStatus(-25300)

  # Framework constants: plain `importc`, so each gets an `extern`
  # declaration in the generated C. With `nodecl` nothing declares them (this
  # module includes no framework header) and clang refuses the build with
  # "use of undeclared identifier 'kSecClass'". The declared type only has to
  # give the right size for the address taken or the pointer read; the linker
  # binds the real symbols from the frameworks above.
  var
    kCFTypeDictionaryKeyCallBacks {.importc.}: byte
    kCFTypeDictionaryValueCallBacks {.importc.}: byte
    kSecClass {.importc.}: CFStringRef
    kSecClassGenericPassword {.importc.}: CFStringRef
    kSecAttrService {.importc.}: CFStringRef
    kSecAttrAccount {.importc.}: CFStringRef
    kSecReturnData {.importc.}: CFStringRef
    kSecMatchLimit {.importc.}: CFStringRef
    kSecMatchLimitOne {.importc.}: CFStringRef
    kCFBooleanTrue {.importc.}: CFTypeRef

  proc CFStringCreateWithBytes(alloc: CFAllocatorRef, bytes: ptr uint8,
                               numBytes: CFIndex, encoding: CFStringEncoding,
                               isExternalRepresentation: bool): CFStringRef {.importc, cdecl.}
  proc CFDataGetBytePtr(data: CFDataRef): ptr uint8 {.importc, cdecl.}
  proc CFDataGetLength(data: CFDataRef): CFIndex {.importc, cdecl.}
  proc CFDictionaryCreateMutable(alloc: CFAllocatorRef, capacity: CFIndex,
                                 keyCallBacks, valueCallBacks: pointer): CFMutableDictionaryRef {.importc, cdecl.}
  proc CFDictionarySetValue(d: CFMutableDictionaryRef, key, value: pointer) {.importc, cdecl.}
  proc CFRelease(cf: CFTypeRef) {.importc, cdecl.}
  proc SecItemCopyMatching(query: CFDictionaryRef, result: ptr CFTypeRef): OSStatus {.importc, cdecl.}

  proc cfStr(s: string): CFStringRef =
    if s.len == 0:
      CFStringCreateWithBytes(nil, nil, 0, kCFStringEncodingUTF8, false)
    else:
      CFStringCreateWithBytes(nil, cast[ptr uint8](unsafeAddr s[0]),
                              CFIndex(s.len), kCFStringEncodingUTF8, false)

  proc lookupKeychain(account: string): tuple[found: Option[string], err: string] =
    let svc = cfStr(MclCredentialSchemaName)
    let acc = cfStr(account)
    let q = CFDictionaryCreateMutable(nil, 0, addr kCFTypeDictionaryKeyCallBacks,
                                      addr kCFTypeDictionaryValueCallBacks)
    CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword)
    CFDictionarySetValue(q, kSecAttrService, svc)
    CFDictionarySetValue(q, kSecAttrAccount, acc)
    CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue)
    CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne)
    var item: CFTypeRef = nil
    let status = SecItemCopyMatching(q, addr item)
    CFRelease(q)
    CFRelease(svc)
    CFRelease(acc)
    if status == errSecItemNotFound:
      return (none(string), "")
    if status != errSecSuccess:
      return (none(string), "Keychain lookup failed (OSStatus " & $status & ")")
    if item == nil:
      return (none(string), "")
    let n = int(CFDataGetLength(item))
    var outStr = newString(n)
    if n > 0:
      copyMem(addr outStr[0], CFDataGetBytePtr(item), n)
    CFRelease(item)
    return (some(outStr), "")

elif defined(windows):
  type
    DWORD = uint32
    FILETIME = object
      dwLowDateTime, dwHighDateTime: DWORD
    CREDENTIALW = object
      Flags: DWORD
      Type: DWORD
      TargetName: ptr Utf16Char
      Comment: ptr Utf16Char
      LastWritten: FILETIME
      CredentialBlobSize: DWORD
      CredentialBlob: ptr byte
      Persist: DWORD
      AttributeCount: DWORD
      Attributes: pointer
      TargetAlias: ptr Utf16Char
      UserName: ptr Utf16Char

  const
    CRED_TYPE_GENERIC = DWORD(1)
    ERROR_NOT_FOUND = DWORD(1168)

  proc CredReadW(target: ptr Utf16Char, credType, flags: DWORD,
                 cred: ptr ptr CREDENTIALW): int32 {.stdcall, dynlib: "advapi32.dll", importc: "CredReadW".}
  proc CredFree(p: pointer) {.stdcall, dynlib: "advapi32.dll", importc: "CredFree".}
  proc GetLastError(): DWORD {.stdcall, dynlib: "kernel32.dll", importc: "GetLastError".}

  proc lookupWinCred(account: string): tuple[found: Option[string], err: string] =
    var target = newWideCString(MclCredentialSchemaName & ":" & account)
    var outCred: ptr CREDENTIALW = nil
    if CredReadW(cast[ptr Utf16Char](addr target[0]), CRED_TYPE_GENERIC, 0, addr outCred) == 0:
      let code = GetLastError()
      if code == ERROR_NOT_FOUND:
        return (none(string), "")
      return (none(string), "Windows Credential Manager lookup failed (" & $code & ")")
    if outCred == nil:
      return (none(string), "")
    let n = int(outCred.CredentialBlobSize)
    var outStr = newString(n)
    if n > 0:
      copyMem(addr outStr[0], outCred.CredentialBlob, n)
    CredFree(outCred)
    return (some(outStr), "")

# ---------------------------------------------------------------------------
# Config & environment helpers
# ---------------------------------------------------------------------------

proc currentEnvTable*(): Table[string, string] =
  ## Snapshots the current process environment into a table.
  result = initTable[string, string]()
  for k, v in envPairs():
    result[k] = v

proc mclConfigPath*(env: Table[string, string]): string =
  ## Resolves the `mcl` config.toml path matching `metacraft-cli/src/mclpkg/config.nim`.
  let override = env.getOrDefault("MCL_CONFIG_FILE", "").strip()
  if override.len > 0:
    return override
  when defined(windows):
    let appData = env.getOrDefault("APPDATA", "")
    let base = if appData.len > 0: appData else: env.getOrDefault("USERPROFILE", ".")
    return base / "mcl" / "config.toml"
  else:
    let xdg = env.getOrDefault("XDG_CONFIG_HOME", "")
    let base = if xdg.len > 0: xdg else: env.getOrDefault("HOME", ".") / ".config"
    return base / "mcl" / "config.toml"

proc mclPlaintextCredentialsPath*(env: Table[string, string]): string =
  ## Test-only plaintext fixture path matching `metacraft-cli/src/mclpkg/credstore.nim`.
  let xdg = env.getOrDefault("XDG_CONFIG_HOME", "")
  let base = if xdg.len > 0: xdg else: env.getOrDefault("HOME", ".") / ".config"
  return base / "mcl" / "credentials.json"

proc unquoteTomlString(raw: string): string =
  let s = raw.strip()
  if s.len >= 2 and ((s[0] == '"' and s[^1] == '"') or (s[0] == '\'' and s[^1] == '\'')):
    return s[1 .. ^2]
  s

proc stripTomlComment(line: string): string =
  var inDouble = false
  var inSingle = false
  for i, ch in line:
    if ch == '"' and not inSingle:
      inDouble = not inDouble
    elif ch == '\'' and not inDouble:
      inSingle = not inSingle
    elif ch == '#' and not inDouble and not inSingle:
      return line[0 ..< i].strip()
  line.strip()

proc loadMclProfileConfig*(env: Table[string, string]): MclProfileConfig =
  ## Loads the active `mcl` profile metadata from `config.toml` (if present).
  let path = mclConfigPath(env)
  result = MclProfileConfig(
    profileName: env.getOrDefault("MCL_PROFILE", "").strip(),
    configPath: path,
  )

  if fileExists(path):
    try:
      var section = ""
      var profiles = initTable[string, Table[string, string]]()
      var defaultProf = ""
      for rawLine in readFile(path).splitLines():
        let line = stripTomlComment(rawLine)
        if line.len == 0:
          continue
        if line.startsWith("[") and line.endsWith("]"):
          section = line[1 .. ^2].strip()
          continue
        let eqIdx = line.find('=')
        if eqIdx <= 0:
          continue
        let key = line[0 ..< eqIdx].strip()
        let val = unquoteTomlString(line[eqIdx + 1 .. ^1])
        if section.len == 0 and key == "default_profile":
          defaultProf = val
        elif section.startsWith("profile."):
          let profName = unquoteTomlString(section[8 .. ^1])
          if profName notin profiles:
            profiles[profName] = initTable[string, string]()
          profiles[profName][key] = val

      if result.profileName.len == 0:
        result.profileName = if defaultProf.len > 0: defaultProf else: "default"
      if result.profileName in profiles:
        let prof = profiles[result.profileName]
        result.apiUrl = prof.getOrDefault("api", "")
        result.org = prof.getOrDefault("org", "")
        result.issuer = prof.getOrDefault("issuer", "")
        result.subject = prof.getOrDefault("subject", "")
    except CatchableError:
      discard

  if result.profileName.len == 0:
    result.profileName = "default"

  # Environment overrides take precedence over config.toml profile fields.
  let envOrg = env.getOrDefault("MCL_ORG", "").strip()
  if envOrg.len > 0:
    result.org = envOrg

proc parseCredentialBlob(raw: string): tuple[
    accessToken, refreshToken, clientId, endpoint, subject: string,
    expiresAt: int64, ok: bool] =
  ## Parses either a JSON credential record emitted by `mcl auth login`
  ## (`{"access_token": ..., "refresh_token": ..., "endpoint": ..., "expires_at": ..., "subject": ...}`)
  ## or a bare token string.
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return ("", "", "", "", "", 0'i64, false)
  if trimmed.startsWith("{"):
    try:
      let node = parseJson(trimmed)
      if node.kind == JObject:
        let tok = node{"access_token"}.getStr("").strip()
        if tok.len == 0:
          return ("", "", "", "", "", 0'i64, false)
        return (
          tok,
          node{"refresh_token"}.getStr("").strip(),
          node{"client_id"}.getStr("").strip(),
          node{"endpoint"}.getStr("").strip(),
          node{"subject"}.getStr("").strip(),
          node{"expires_at"}.getBiggestInt(0).int64,
          true,
        )
    except CatchableError:
      return ("", "", "", "", "", 0'i64, false)
  return (trimmed, "", "", "", "", 0'i64, true)

proc tryRefreshMclGrant*(issuerUrl, clientId, refreshToken: string): tuple[
    ok: bool, token: string, expiresAt: int64, err: string] =
  ## Attempts an OIDC refresh grant via `src/ct/identity/oidc.nim:refreshGrant`
  ## when an `mcl auth login` session has expired and carries a `refresh_token`.
  if issuerUrl.len == 0 or refreshToken.len == 0:
    return (false, "", 0'i64, "")
  let effectiveClientId = if clientId.len > 0: clientId else: "mcl-cli"
  try:
    let transport = newIssuerHttpTransport(timeoutMs = 5_000)
    let client = newOidcClient(transport, issuerUrl, effectiveClientId)
    let discErr = waitFor client.discover()
    if discErr.len > 0:
      return (false, "", 0'i64, discErr)
    let grantRes = waitFor client.refreshGrant(refreshToken)
    if grantRes.error.len > 0:
      return (false, "", 0'i64, grantRes.error)
    let newTok =
      if grantRes.grant.secretAccessToken.len > 0: grantRes.grant.secretAccessToken
      else: grantRes.grant.idToken
    if newTok.len == 0:
      return (false, "", 0'i64, "OIDC refresh response contained no access or ID token")
    return (true, newTok, grantRes.grant.expiresAt, "")
  except CatchableError as e:
    return (false, "", 0'i64, e.msg)

proc resolveBaseUrlFromEnv*(env: Table[string, string],
                            cliBaseUrl: Option[string],
                            profile: MclProfileConfig,
                            credentialEndpoint: string = ""): string =
  ## Resolves the CodeTracer CI API base URL.
  if cliBaseUrl.isSome and cliBaseUrl.get().strip().len > 0:
    return cliBaseUrl.get().strip().strip(leading = false, chars = {'/'})
  for key in ["CODETRACER_CI_URL", "CODETRACER_REMOTE_BASE_URL"]:
    let v = env.getOrDefault(key, "").strip()
    if v.len > 0:
      return v.strip(leading = false, chars = {'/'})
  let mclApi = env.getOrDefault("MCL_API_URL", "").strip()
  if mclApi.len > 0:
    return mclApi.strip(leading = false, chars = {'/'})
  if credentialEndpoint.len > 0:
    return credentialEndpoint.strip(leading = false, chars = {'/'})
  if profile.apiUrl.len > 0:
    return profile.apiUrl.strip(leading = false, chars = {'/'})
  return DefaultCiBaseUrl

proc resolveOrgFromEnv*(env: Table[string, string],
                        cliOrg: Option[string],
                        profile: MclProfileConfig): string =
  ## Resolves the target organization (slug or tenant UUID).
  if cliOrg.isSome and cliOrg.get().strip().len > 0:
    return cliOrg.get().strip()
  for key in ["CODETRACER_ORG", "CODETRACER_TENANT", "MCL_ORG"]:
    let v = env.getOrDefault(key, "").strip()
    if v.len > 0:
      return v
  return profile.org

proc lookupMclStoreRecord(env: Table[string, string],
                          profileName: string): tuple[
                            found: Option[string],
                            source: MclAuthSource,
                            err: string] =
  let backend = env.getOrDefault("MCL_CREDENTIAL_STORE", "").strip().toLowerAscii()
  if backend == "none":
    return (none(string), masNone, "")
  if backend == "plaintext-file":
    let p = mclPlaintextCredentialsPath(env)
    if not fileExists(p):
      return (none(string), masNone, "")
    try:
      let doc = parseJson(readFile(p))
      if doc.kind == JObject and doc.hasKey(profileName) and doc[profileName].kind == JString:
        return (some(doc[profileName].getStr()), masMclPlaintextFixture, "")
      return (none(string), masNone, "")
    except CatchableError as e:
      return (none(string), masNone, "Failed to read mcl credential fixture: " & e.msg)

  when defined(linux) or defined(bsd):
    let res = lookupLibsecret(profileName)
    return (res.found, if res.found.isSome: masMclKeyring else: masNone, res.err)
  elif defined(macosx):
    let res = lookupKeychain(profileName)
    return (res.found, if res.found.isSome: masMclKeyring else: masNone, res.err)
  elif defined(windows):
    let res = lookupWinCred(profileName)
    return (res.found, if res.found.isSome: masMclKeyring else: masNone, res.err)
  else:
    return (none(string), masNone, "Unsupported platform credential store")

proc resolveMclAuth*(env: Table[string, string],
                     cliToken: Option[string] = none(string),
                     cliBaseUrl: Option[string] = none(string),
                     cliOrg: Option[string] = none(string),
                     allowRunnerToken: bool = false,
                     nowUnix: int64 = 0'i64): MclAuthResolution =
  ## Resolves authentication strictly from `mcl login` credentials (and
  ## optionally `CODETRACER_TOKEN` / `--token` for CI pipeline runner tokens
  ## when `allowRunnerToken` is true).
  let profile = loadMclProfileConfig(env)
  let currentUnix = if nowUnix > 0: nowUnix else: epochTime().int64

  result = MclAuthResolution(
    authenticated: false,
    source: masNone,
    profile: profile.profileName,
    baseUrl: resolveBaseUrlFromEnv(env, cliBaseUrl, profile),
    org: resolveOrgFromEnv(env, cliOrg, profile),
    subject: profile.subject,
    remedy: MclLoginRemedy,
  )

  # 1. Pipeline runner token (for `ct ci start|attach|exec|finish|run|log` or explicit CI automation).
  if allowRunnerToken:
    if cliToken.isSome and cliToken.get().strip().len > 0:
      result.authenticated = true
      result.token = cliToken.get().strip()
      result.source = masCiRunnerToken
      return
    let runnerEnv = env.getOrDefault("CODETRACER_TOKEN", "").strip()
    if runnerEnv.len > 0:
      result.authenticated = true
      result.token = runnerEnv
      result.source = masCiRunnerToken
      return

  # 2. `MCL_TOKEN` environment variable.
  let mclEnvToken = env.getOrDefault("MCL_TOKEN", "").strip()
  if mclEnvToken.len > 0:
    result.authenticated = true
    result.token = mclEnvToken
    result.source = masMclEnv
    return

  # 3. `MCL_TOKEN_FILE` broker/session file.
  let mclTokenFile = env.getOrDefault("MCL_TOKEN_FILE", "").strip()
  if mclTokenFile.len > 0:
    if fileExists(mclTokenFile):
      try:
        let parsed = parseCredentialBlob(readFile(mclTokenFile))
        if parsed.ok:
          result.token = parsed.accessToken
          result.source = masMclTokenFile
          result.endpoint = parsed.endpoint
          if parsed.subject.len > 0:
            result.subject = parsed.subject
          result.expiresAt = parsed.expiresAt
          result.baseUrl = resolveBaseUrlFromEnv(env, cliBaseUrl, profile, parsed.endpoint)
          if parsed.expiresAt > 0 and parsed.expiresAt <= currentUnix:
            result.expired = true
            result.authenticated = false
            result.error = "mcl login session has expired."
            return
          result.authenticated = true
          return
      except CatchableError as e:
        result.error = "Failed to read MCL_TOKEN_FILE: " & e.msg
        return
    else:
      result.error = "MCL_TOKEN_FILE does not exist: " & mclTokenFile
      return

  # 4. `mcl` OS credential store (`com.metacraft-labs.mcl` / active profile).
  let storeRes = lookupMclStoreRecord(env, profile.profileName)
  if storeRes.found.isSome:
    let parsed = parseCredentialBlob(storeRes.found.get())
    if parsed.ok:
      result.token = parsed.accessToken
      result.source = storeRes.source
      result.endpoint = parsed.endpoint
      if parsed.subject.len > 0:
        result.subject = parsed.subject
      result.expiresAt = parsed.expiresAt
      result.baseUrl = resolveBaseUrlFromEnv(env, cliBaseUrl, profile, parsed.endpoint)
      if parsed.expiresAt > 0 and parsed.expiresAt <= currentUnix:
        if parsed.refreshToken.len > 0 and profile.issuer.len > 0 and
           env.getOrDefault("MCL_DISABLE_REFRESH", "") != "1":
          let refreshed = tryRefreshMclGrant(profile.issuer, parsed.clientId, parsed.refreshToken)
          if refreshed.ok:
            result.token = refreshed.token
            result.expiresAt = refreshed.expiresAt
            result.authenticated = true
            return
        result.expired = true
        result.authenticated = false
        result.error = "mcl login session has expired."
        return
      result.authenticated = true
      return
    else:
      result.error = "Stored mcl credential record for profile '" & profile.profileName & "' is malformed."
      return

  # 5. Legacy/transitional fallback: `~/.config/codetracer/remote.config`
  #    (skipped when `MCL_CREDENTIAL_STORE=none` for strict isolated testing).
  let backend = env.getOrDefault("MCL_CREDENTIAL_STORE", "").strip().toLowerAscii()
  if backend != "none":
    let rcDir = env.getOrDefault("CODETRACER_REMOTE_CONFIG_DIR", "").strip()
    let rcPath = if rcDir.len > 0: rcDir / "remote.config" else: ""
    let rc = initRemoteConfig(rcPath)
    let rcToken = rc.readConfigValue(BearerTokenKey).strip()
    if rcToken.len > 0:
      result.authenticated = true
      result.token = rcToken
      result.source = masRemoteConfig
      let rcUrl = rc.readConfigValue(RemoteUrlKey).strip()
      if rcUrl.len > 0 and result.baseUrl == DefaultCiBaseUrl:
        result.baseUrl = rcUrl.strip(leading = false, chars = {'/'})
      let rcOrg = rc.readConfigValue(DefaultOrganizationKey).strip()
      if rcOrg.len > 0 and result.org.len == 0:
        result.org = rcOrg
      return

  if storeRes.err.len > 0:
    result.error = "No mcl login credentials found (" & storeRes.err & ")."
  else:
    result.error = "Not authenticated with CodeTracer CI (no mcl login credentials found for profile '" & profile.profileName & "')."

proc resolveMclAuth*(cliToken: Option[string] = none(string),
                     cliBaseUrl: Option[string] = none(string),
                     cliOrg: Option[string] = none(string),
                     allowRunnerToken: bool = false): MclAuthResolution =
  ## Convenience overload reading the current process environment.
  resolveMclAuth(currentEnvTable(), cliToken, cliBaseUrl, cliOrg, allowRunnerToken)

proc toJson*(auth: MclAuthResolution): JsonNode =
  ## Serializes auth status safely (never includes the raw secret token).
  %*{
    "authenticated": auth.authenticated,
    "source": $auth.source,
    "profile": auth.profile,
    "baseUrl": auth.baseUrl,
    "org": auth.org,
    "subject": auth.subject,
    "expired": auth.expired,
    "expiresAt": auth.expiresAt,
    "error": auth.error,
    "remedy": if auth.authenticated: "" else: auth.remedy,
  }
