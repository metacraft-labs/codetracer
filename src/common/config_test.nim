## The config schema accepts the shipped default config, and config files
## written by older releases.
##
## `loadConfig` reads a config file strictly against `ConfigObject`, and when
## the schema rejects a file it REPLACES the user's file with the default one.
## So removing a key from the shipped `default_config.yaml` is only safe while
## the schema still accepts the key in an existing file, and adding a key to
## the schema is only safe while an existing file that lacks it still loads.
##
## The `traceSharing` section is the case in point: the shipped default now
## carries only `enabled`, and a file from an older release still carries
## `baseUrl`, `downloadApi`, `deleteApi` and `getUploadUrlApi`.  Both must
## load.
##
## No mocks: each case parses real YAML text with the real loader
## (`parseConfig`, the parsing half of `loadConfig`).  `loadConfig` itself is
## not driven, because on a schema mismatch it would overwrite the config file
## in the developer's own `~/.config/codetracer`.

import std / [unittest, strutils]

import config

const shippedDefault = staticRead("../config/default_config.yaml")

proc withTraceSharing(body: string): string =
  ## The shipped default with its `traceSharing:` section replaced by `body`.
  var lines: seq[string] = @[]
  var skipping = false
  for line in shippedDefault.splitLines():
    if line.startsWith("traceSharing:"):
      skipping = true
      lines.add body.strip(leading = false)
      continue
    if skipping:
      if line.startsWith("  ") or line.len == 0:
        if line.len == 0:
          skipping = false
          lines.add line
        continue
      skipping = false
    lines.add line
  lines.join("\n")

proc traceSharingSection(text: string): string =
  ## The `traceSharing:` block of a config, alone: its header and the indented
  ## lines under it. Other sections may carry keys of the same name
  ## (`agentHarbor` has its own `baseUrl`).
  var inside = false
  for line in text.splitLines():
    if line.startsWith("traceSharing:"):
      inside = true
    elif inside and line.len > 0 and not line.startsWith(" "):
      break
    if inside:
      result.add line & "\n"

suite "config schema — traceSharing":

  test "the shipped default carries no sharing-service URLs":
    let section = traceSharingSection(shippedDefault)
    check "traceSharing:" in section
    for key in ["baseUrl", "downloadApi", "deleteApi", "getUploadUrlApi"]:
      check key notin section

  test "the shipped default loads":
    let config = parseConfig(shippedDefault)
    check config.traceSharing.enabled
    check config.traceSharing.baseUrl == ""

  test "a config from an older release, with the legacy keys, still loads":
    let legacy = withTraceSharing("""
traceSharing:
  enabled: true
  baseUrl: "http://localhost:55504/api/codetracer/v1"
  downloadApi: "/download"
  deleteApi: "/delete"
  getUploadUrlApi: "/get/upload/url"
""")
    check "getUploadUrlApi" in legacy
    let config = parseConfig(legacy)
    check config.traceSharing.enabled
    check config.traceSharing.baseUrl == "http://localhost:55504/api/codetracer/v1"
    check config.traceSharing.deleteApi == "/delete"

  test "a config with traceSharing disabled and nothing else loads":
    let config = parseConfig(withTraceSharing("""
traceSharing:
  enabled: false
"""))
    check not config.traceSharing.enabled

  test "a key the schema does not know is still refused":
    # The strictness `loadConfig` relies on, kept honest: if this ever started
    # passing, the cases above would prove nothing.
    expect CatchableError:
      discard parseConfig(withTraceSharing("""
traceSharing:
  enabled: true
  notARealKey: 1
"""))

proc withoutWindow(): string =
  ## The shipped default with its `window:` section removed — the shape of
  ## every config file written before PLAT-69 added it.
  var lines: seq[string] = @[]
  var skipping = false
  for line in shippedDefault.splitLines():
    if line.startsWith("window:"):
      skipping = true
      continue
    if skipping and line.startsWith("  "):
      continue
    skipping = false
    lines.add line
  lines.join("\n")

suite "config schema — window (PLAT-69)":

  test "the shipped default carries the window entry, and it loads":
    check "\nwindow:\n" in shippedDefault
    let config = parseConfig(shippedDefault)
    check config.window.initial == "maximized"
    check (config.window.width, config.window.height) == (1900, 1400)

  test "a config from before the entry existed still loads, maximized":
    let older = withoutWindow()
    check "\nwindow:" notin older
    let config = parseConfig(older)
    check config.window.initial == "maximized"
    check (config.window.width, config.window.height) == (1900, 1400)

  test "a window entry that gives only some of its keys loads":
    let config = parseConfig(withoutWindow() & "\nwindow:\n  initial: windowed\n")
    check config.window.initial == "windowed"
    check (config.window.width, config.window.height) == (1900, 1400)

proc withoutGutterKeys(keys: openArray[string]): string =
  ## The shipped default with the named keys of its `editor.gutter:` section
  ## removed: the shape of a config file written before those keys existed.
  var lines: seq[string] = @[]
  var inGutter = false
  for line in shippedDefault.splitLines():
    if line.startsWith("  gutter:"):
      inGutter = true
    elif line.len > 0 and not line.startsWith("    "):
      inGutter = false
    if inGutter and line.strip().split(':')[0] in keys:
      continue
    lines.add line
  lines.join("\n")

suite "config schema — editor gutter":

  test "the UNMODIFIED shipped default parses, with its gutter style and diagnostics":
    # The file a fresh install copies into the user's configuration. If it
    # does not parse, `loadConfig` takes its schema-error path on the very
    # first run.
    check "\n    style: \"rail\"\n" in shippedDefault
    check "\n    showDiagnostics: true\n" in shippedDefault
    let config = parseConfig(shippedDefault)
    check config.editor.gutter.style == "rail"
    check config.editor.gutter.showDiagnostics
    check config.editor.gutter.showGitChanges

  test "a config from before the gutter style existed still loads, as rail":
    let older = withoutGutterKeys(["style", "showDiagnostics"])
    check "\n    style:" notin older
    let config = parseConfig(older)
    check config.editor.gutter.style == "rail"
    check config.editor.gutter.showDiagnostics

  test "a gutter style the user chose is read":
    let config = parseConfig(shippedDefault.replace("\n    style: \"rail\"\n",
                                                    "\n    style: \"compact\"\n"))
    check config.editor.gutter.style == "compact"
