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
## load.  `deleteApi` is retired (`RetiredTraceSharingKeys`): the loader reads
## past it, no code can read it, and `loadConfig` warns about it in one line.
##
## No mocks: each case parses real YAML text with the real loader
## (`parseConfig`, the parsing half of `loadConfig`).  The two cases that drive
## `loadConfig` itself give it a folder of their own holding a `.config.yaml`,
## which it finds before the user's file.  On a schema mismatch `loadConfig`
## overwrites the file it loaded, so it is never pointed at the user's own.

import std / [unittest, strutils, os, tempfiles]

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

const legacyTraceSharing = """
traceSharing:
  enabled: true
  baseUrl: "http://localhost:55504/api/codetracer/v1"
  downloadApi: "/download"
  deleteApi: "/delete"
  getUploadUrlApi: "/get/upload/url"
"""
  ## The `traceSharing:` section of a config file from an older release.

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
    let legacy = withTraceSharing(legacyTraceSharing)
    check "getUploadUrlApi" in legacy
    let config = parseConfig(legacy)
    check config.traceSharing.enabled
    check config.traceSharing.baseUrl == "http://localhost:55504/api/codetracer/v1"
    check config.traceSharing.downloadApi == "/download"
    check config.traceSharing.getUploadUrlApi == "/get/upload/url"
    # `deleteApi` is read past, and there is no field left to read it from.
    check not compiles(config.traceSharing.deleteApi)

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

suite "config schema — retired keys":

  test "the retired deleteApi is accepted and named":
    let legacy = withTraceSharing(legacyTraceSharing)
    check "  deleteApi: \"/delete\"" in legacy
    discard parseConfig(legacy)
    check retiredConfigKeys(legacy) == @["traceSharing.deleteApi"]

  test "a config without a retired key names none":
    check retiredConfigKeys(shippedDefault).len == 0
    let withoutDeleteApi = withTraceSharing(
      legacyTraceSharing.replace("  deleteApi: \"/delete\"\n", ""))
    check "deleteApi" notin withoutDeleteApi
    discard parseConfig(withoutDeleteApi)
    check retiredConfigKeys(withoutDeleteApi).len == 0

  test "only the traceSharing section's deleteApi is the retired key":
    check retiredConfigKeys("agentHarbor:\n  deleteApi: \"/delete\"\n").len == 0
    check retiredConfigKeys("deleteApi: \"/delete\"\n").len == 0

  test "text that does not parse names none, and does not raise":
    check retiredConfigKeys("traceSharing: [unclosed").len == 0
    check retiredConfigKeys("").len == 0

  test "the warning is one line naming the file and the key":
    let note = retiredConfigKeyNote("/home/u/.config.yaml", "traceSharing.deleteApi")
    check note == "warning: /home/u/.config.yaml: traceSharing.deleteApi " &
      "is deprecated and ignored; remove it from the file"
    check '\n' notin note

  test "loadConfig loads an older config, keeps it, and warns once":
    let dir = createTempDir("ct-config-retired-", "")
    defer: removeDir(dir)
    let file = dir / ".config.yaml"
    let legacy = withTraceSharing(legacyTraceSharing)
    writeFile(file, legacy)
    let notesPath = dir / "notes.txt"
    var notes = open(notesPath, fmWrite)
    let config = loadConfig(folder = dir, inTest = false, notes = notes)
    notes.close()
    # `check`, not `require`: std/unittest's `require` quits the whole
    # program, which would hide this case's name and every case after it.
    check not config.isNil
    if not config.isNil:
      check config.traceSharing.enabled
      check config.traceSharing.downloadApi == "/download"
    # Loaded, not recovered: the recovery path would have replaced the file.
    check readFile(file) == legacy
    check readFile(notesPath) ==
      retiredConfigKeyNote(file, "traceSharing.deleteApi") & "\n"

  test "loadConfig writes no warning for a config without a retired key":
    let dir = createTempDir("ct-config-current-", "")
    defer: removeDir(dir)
    writeFile(dir / ".config.yaml", shippedDefault)
    let notesPath = dir / "notes.txt"
    var notes = open(notesPath, fmWrite)
    let config = loadConfig(folder = dir, inTest = false, notes = notes)
    notes.close()
    check not config.isNil
    check readFile(notesPath) == ""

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
