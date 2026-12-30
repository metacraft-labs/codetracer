## ct/extensions_cli.nim — `ct extensions` CLI subcommand (EXT-AREQ3).
##
## Subcommands:
##   ct extensions search [query] [--category=CAT] [--url=URL] [--json]
##   ct extensions info <id> [--url=URL] [--json]
##   ct extensions install <id[@version] | path/to/file.ctext> [--sha256=HEX] [--url=URL] [--json]
##   ct extensions update [id] [--url=URL] [--json]
##   ct extensions uninstall <id> [--json]
##   ct extensions list [--json]
##   ct extensions enable <id> [--json]
##   ct extensions disable <id> [--json]
##   ct extensions publish <path/to/file.ctext> [--token=TOK] [--category=CAT] [--summary=TXT] [--url=URL] [--json]

import std/[json, os, strutils]

import ../common/[extension_archive, extensions_config]
import ./extensions_client

const ExtensionsUsage* = """usage: ct extensions <command> [options]

Commands:
  search [query]                Search the Extensions Marketplace
  info <id>                     Show extension metadata, permissions, and versions
  install <id[@ver] | .ctext>   Install from Marketplace (SHA-256 + pinned Ed25519 signature
                                verified) or a local .ctext archive (sideload)
  update [id]                   Update installed extension(s) to latest version
  uninstall <id>                Uninstall an extension
  list                          List installed extensions
  enable <id>                   Enable an installed extension
  disable <id>                  Disable an installed extension
  publish <file.ctext>          Publish a .ctext package (authenticated)

Common options:
  --url=<marketplace-url>       Override marketplace_url from config.toml
  --config=<path/config.toml>   Explicit config.toml path
  --json                        Emit machine-readable JSON output
"""

type
  ParsedExtCli* = object
    subcmd*: string
    positionals*: seq[string]
    url*: string
    configPath*: string
    category*: string
    sha256*: string
    token*: string
    summary*: string
    changelog*: string
    asJson*: bool
    showHelp*: bool
    error*: string

proc parseExtCliArgs*(args: seq[string]): ParsedExtCli =
  var i = 0
  while i < args.len:
    let a = args[i]
    if a == "-h" or a == "--help":
      result.showHelp = true
      return
    elif a == "--json":
      result.asJson = true
    elif a.startsWith("--url="):
      result.url = a["--url=".len .. ^1]
    elif a == "--url" and i + 1 < args.len:
      inc i; result.url = args[i]
    elif a.startsWith("--config="):
      result.configPath = a["--config=".len .. ^1]
    elif a == "--config" and i + 1 < args.len:
      inc i; result.configPath = args[i]
    elif a.startsWith("--category="):
      result.category = a["--category=".len .. ^1]
    elif a == "--category" and i + 1 < args.len:
      inc i; result.category = args[i]
    elif a.startsWith("--sha256="):
      result.sha256 = a["--sha256=".len .. ^1]
    elif a == "--sha256" and i + 1 < args.len:
      inc i; result.sha256 = args[i]
    elif a.startsWith("--token="):
      result.token = a["--token=".len .. ^1]
    elif a == "--token" and i + 1 < args.len:
      inc i; result.token = args[i]
    elif a.startsWith("--summary="):
      result.summary = a["--summary=".len .. ^1]
    elif a == "--summary" and i + 1 < args.len:
      inc i; result.summary = args[i]
    elif a.startsWith("--changelog="):
      result.changelog = a["--changelog=".len .. ^1]
    elif a == "--changelog" and i + 1 < args.len:
      inc i; result.changelog = args[i]
    elif a.startsWith("-"):
      result.error = "unknown option: " & a
      return
    else:
      if result.subcmd.len == 0:
        result.subcmd = a
      else:
        result.positionals.add(a)
    inc i

proc extensionsRunUnchecked(args: seq[string]; userRoot = ""; componentsRoot = ""): tuple[code: int, stdoutText: string, stderrText: string] =
  let parsed = parseExtCliArgs(args)
  if parsed.showHelp or parsed.subcmd.len == 0 or parsed.subcmd == "help":
    return (0, ExtensionsUsage, "")
  if parsed.error.len > 0:
    return (2, "", "ct extensions: " & parsed.error & "\n" & ExtensionsUsage)

  let cfg = loadExtensionsConfig(explicitPath = parsed.configPath, urlOverride = parsed.url)
  if cfg.ignoredLegacyKeys.len > 0:
    stderr.writeLine("ct extensions: warning: ignoring obsolete [extensions] key(s) " &
      cfg.ignoredLegacyKeys.join(", ") & " in " & cfg.sourcePath &
      "; packages are verified only against trusted_signing_keys")

  case parsed.subcmd
  of "search":
    let query = parsed.positionals.join(" ")
    let res = searchMarketplace(cfg, query = query, category = parsed.category, userRoot = userRoot)
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "error": res.error}), "")
      return (1, "", "ct extensions search: " & res.error)
    if parsed.asJson:
      var items = newJArray()
      for it in res.items:
        items.add(%*{
          "id": it.id,
          "display_name": it.displayName,
          "publisher": it.publisher,
          "verified_publisher": it.verifiedPublisher,
          "summary": it.summary,
          "category": it.category,
          "latest_version": it.latestVersion,
          "downloads": it.downloads,
          "capabilities": it.capabilities,
          "sha256": it.sha256,
          # true only when the signature verifies under a pinned key
          "signed": it.signature.len > 0 and verifyMarketplacePackageSignature(
            cfg, it.id, it.latestVersion, it.sha256, it.signature).ok,
        })
      return (0, $(%*{"ok": true, "from_cache": res.fromCache, "total": res.total, "items": items}), "")
    var lines: seq[string] = @[]
    if res.fromCache:
      lines.add("[offline cache]")
    if res.items.len == 0:
      lines.add("No extensions matched.")
    else:
      for it in res.items:
        let badge = if it.verifiedPublisher: " [verified]" else: ""
        lines.add(it.id & "@" & it.latestVersion & "  " & it.displayName & badge & "  (" & it.category & ", " & $it.downloads & " downloads)")
        if it.summary.len > 0:
          lines.add("  " & it.summary)
    return (0, lines.join("\n"), "")

  of "info":
    if parsed.positionals.len < 1:
      return (2, "", "usage: ct extensions info <id>")
    let res = fetchExtensionDetail(cfg, parsed.positionals[0], userRoot = userRoot)
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "error": res.error}), "")
      return (1, "", "ct extensions info: " & res.error)
    let d = res.detail
    if parsed.asJson:
      var vers = newJArray()
      for v in d.versions:
        vers.add(%*{
          "version": v.version,
          "sha256": v.sha256,
          "size_bytes": v.sizeBytes,
          "signature": v.signature,
          "published_at": v.publishedAt,
          "changelog": v.changelog,
        })
      return (0, $(%*{
        "ok": true,
        "from_cache": res.fromCache,
        "id": d.id,
        "display_name": d.displayName,
        "publisher": d.publisher,
        "verified_publisher": d.verifiedPublisher,
        "summary": d.summary,
        "category": d.category,
        "latest_version": d.latestVersion,
        "capabilities": d.capabilities,
        "contributions": d.contributions,
        "versions": vers,
        "readme": d.readme,
      }), "")
    var lines = @[
      d.displayName & " (" & d.id & "@" & d.latestVersion & ")",
      "Publisher: " & d.publisher & (if d.verifiedPublisher: " [verified]" else: ""),
      "Category: " & d.category & " | License: " & d.license & " | Downloads: " & $d.downloads,
      "Permissions: " & (if d.capabilities.len > 0: d.capabilities.join(", ") else: "(none)"),
      "Summary: " & d.summary,
    ]
    if d.versions.len > 0:
      lines.add("Versions:")
      for v in d.versions:
        lines.add("  - " & v.version & " (sha256: " & v.sha256[0 .. min(15, v.sha256.high)] & "...)")
    return (0, lines.join("\n"), "")

  of "install":
    if parsed.positionals.len < 1:
      return (2, "", "usage: ct extensions install <id[@version] | path/to/file.ctext> [--sha256=HEX]")
    let target = parsed.positionals[0]
    let isLocalFile = target.endsWith(".ctext") or fileExists(target) or ('/' in target) or ('\\' in target)
    var res: ExtensionInstallResult
    if isLocalFile:
      res = installExtensionFromArchive(
        target,
        expectedSha256 = parsed.sha256,
        userRoot = userRoot,
        componentsRoot = componentsRoot,
      )
    else:
      let atIdx = target.find('@')
      let extId = if atIdx >= 0: target[0 ..< atIdx] else: target
      let extVer = if atIdx >= 0: target[atIdx + 1 .. ^1] else: ""
      res = installExtensionFromMarketplace(
        cfg, extId, extVer,
        userRoot = userRoot,
        componentsRoot = componentsRoot,
      )
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "integrity_failure": res.integrityFailure, "error": res.error}), "")
      return (1, "", "ct extensions install: " & res.error)
    if parsed.asJson:
      return (0, $(%*{"ok": true, "upgraded_from": res.upgradedFrom, "extension": toJson(res.record)}), "")
    let verb = if res.upgradedFrom.len > 0: "Updated " & res.record.id & " " & res.upgradedFrom & " -> " & res.record.version
               else: "Installed " & res.record.id & "@" & res.record.version
    let stateLine =
      if res.record.enabled: "State: enabled"
      else: "State: disabled (run `ct extensions enable " & res.record.id & "` to turn it on)"
    return (0, verb & " (sha256: " & res.record.sha256[0 .. 15] & "...)\nLocation: " & res.record.installDir & "\n" & stateLine, "")

  of "update":
    let targetId = if parsed.positionals.len > 0: parsed.positionals[0] else: ""
    let results = updateExtensions(cfg, id = targetId, userRoot = userRoot, componentsRoot = componentsRoot)
    var anyFail = false
    var arr = newJArray()
    var lines: seq[string] = @[]
    for r in results:
      if not r.ok:
        anyFail = true
        lines.add("error: " & r.error)
        arr.add(%*{"ok": false, "error": r.error})
      elif r.upgradedFrom.len > 0:
        lines.add("Updated " & r.record.id & ": " & r.upgradedFrom & " -> " & r.record.version)
        arr.add(%*{"ok": true, "upgraded_from": r.upgradedFrom, "extension": toJson(r.record)})
      else:
        lines.add(r.record.id & "@" & r.record.version & " is up to date")
        arr.add(%*{"ok": true, "up_to_date": true, "extension": toJson(r.record)})
    if results.len == 0:
      lines.add("No extensions installed.")
    let rc = if anyFail: 1 else: 0
    if parsed.asJson:
      return (rc, $(%*{"ok": not anyFail, "results": arr}), "")
    return (rc, lines.join("\n"), "")

  of "uninstall", "remove":
    if parsed.positionals.len < 1:
      return (2, "", "usage: ct extensions uninstall <id>")
    let res = uninstallExtension(parsed.positionals[0], userRoot = userRoot, componentsRoot = componentsRoot)
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "error": res.error}), "")
      return (1, "", "ct extensions uninstall: " & res.error)
    if parsed.asJson:
      return (0, $(%*{"ok": true, "message": res.message}), "")
    return (0, res.message, "")

  of "enable", "disable":
    if parsed.positionals.len < 1:
      return (2, "", "usage: ct extensions " & parsed.subcmd & " <id>")
    let enabled = parsed.subcmd == "enable"
    let res = setExtensionEnabled(parsed.positionals[0], enabled, userRoot = userRoot,
                                  componentsRoot = componentsRoot)
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "error": res.error}), "")
      return (1, "", "ct extensions " & parsed.subcmd & ": " & res.error)
    if parsed.asJson:
      return (0, $(%*{"ok": true, "message": res.message}), "")
    return (0, res.message, "")

  of "list":
    let items = listInstalledExtensions(userRoot = userRoot, componentsRoot = componentsRoot)
    if parsed.asJson:
      var arr = newJArray()
      for r in items:
        arr.add(toJson(r))
      return (0, $(%*{"ok": true, "extensions": arr}), "")
    if items.len == 0:
      return (0, "No extensions installed.", "")
    var lines: seq[string] = @[]
    for r in items:
      let st = if r.enabled: "enabled" else: "disabled"
      lines.add(r.id & "@" & r.version & "  [" & st & "]  " & r.displayName & "  (" & r.source & ")")
    return (0, lines.join("\n"), "")

  of "publish":
    if parsed.positionals.len < 1:
      return (2, "", "usage: ct extensions publish <path/to/file.ctext> [--token=TOK]")
    let cat = if parsed.category.len > 0: parsed.category else: "tools"
    let res = publishExtensionArchive(
      cfg,
      archivePath = parsed.positionals[0],
      token = parsed.token,
      category = cat,
      summary = parsed.summary,
      changelog = parsed.changelog,
    )
    if not res.ok:
      if parsed.asJson:
        return (1, $(%*{"ok": false, "error": res.error}), "")
      return (1, "", "ct extensions publish: " & res.error)
    if parsed.asJson:
      return (0, $(%*{
        "ok": true,
        "id": res.id,
        "version": res.version,
        "sha256": res.sha256,
        "signature": res.signature,
        "download_url": res.downloadUrl,
        "publisher": res.publisher,
      }), "")
    return (0, "Published " & res.id & "@" & res.version & " (sha256: " & res.sha256 & ")", "")

  else:
    return (2, "", "ct extensions: unknown command '" & parsed.subcmd & "'\n" & ExtensionsUsage)

proc extensionsRun*(args: seq[string]; userRoot = ""; componentsRoot = ""): tuple[code: int, stdoutText: string, stderrText: string] =
  ## Runs a `ct extensions` subcommand. A refusal raised below (e.g. no user
  ## root to install into) becomes a clean non-zero exit, not a crash.
  try:
    extensionsRunUnchecked(args, userRoot, componentsRoot)
  except CatchableError as e:
    (1, "", "ct extensions: " & e.msg)

proc extensionsCommand*(args: seq[string]): int =
  let res = extensionsRun(args)
  if res.stdoutText.len > 0:
    echo res.stdoutText
  if res.stderrText.len > 0:
    stderr.writeLine(res.stderrText)
  res.code
