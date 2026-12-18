## config_toml_test.nim — Unit and integration tests for CodeTracer's TOML
## configuration parser, comment-preserving writer, legacy `.config.yaml`
## importer, and `config_file.nim` live watch/sync (`CFG-AREQ2`).
##
## No mocks: every test runs against real TOML/YAML text, `common/config.nim`,
## and real temporary directories on disk via `common/config_file_write`.

import std/[os, strutils, tables, unittest]

import ./config_toml
import ./config
import ../frontend/viewmodel/host/config_file

const
  ShippedYaml = staticRead("../config/default_config.yaml")
  ShippedToml = staticRead("../config/default_config.toml")

suite "config_toml parser & comment-preserving updater":

  test "parses shipped default_config.toml cleanly into ConfigObject":
    let parsed = parseTomlConfig(ShippedToml)
    check parsed.ok
    check parsed.values["theme"].asString() == "default_dark"
    check parsed.values["editor.wordWrap"].asString() == "off"
    check parsed.values["editor.wordWrapColumn"].asInt() == 80
    check parsed.values["editor.scrollbar.overviewRuler.lanes"].asInt() == 3
    check parsed.values["editor.gutter.style"].asString() == "rail"
    check parsed.values["agentHarbor.agentArgs"].asStringSeq().len == 0

    let cfg = parseConfigToml(ShippedToml)
    check cfg.theme == "default_dark"
    check cfg.editor.wordWrap == "off"
    check cfg.editor.wordWrapColumn == 80
    check cfg.editor.tabSize == 4
    check cfg.editor.scrollbar.visibility == "auto"
    check cfg.editor.scrollbar.overviewRuler.lanes == 3
    check cfg.editor.gutter.style == "rail"
    check cfg.editor.statusBar.visible == true
    check cfg.window.initial == "maximized"
    check cfg.window.width == 1900
    check cfg.window.height == 1400
    check cfg.sharedEditor == true
    check cfg.layoutRenderer == "goldenlayout"

  test "parseConfig auto-detects both TOML and legacy YAML":
    let fromYaml = parseConfig(ShippedYaml)
    let fromToml = parseConfig(ShippedToml)
    check fromYaml.theme == fromToml.theme
    check fromYaml.flow.enabled == fromToml.flow.enabled
    check fromYaml.flow.ui == fromToml.flow.ui
    check fromYaml.editor.wordWrap == fromToml.editor.wordWrap
    check fromYaml.editor.wordWrapColumn == fromToml.editor.wordWrapColumn
    check fromYaml.editor.gutter.style == fromToml.editor.gutter.style
    check fromYaml.window.width == fromToml.window.width

  test "updateTomlKey preserves comments, blank lines, and ordering":
    let sample = """# Top comment
theme = "default_dark" # keep my inline comment

# Editor section
[editor]
# wrap preference
wordWrap = "off" # inline wrap note
wordWrapColumn = 80

[editor.gutter]
style = "rail"
"""
    let u1 = updateTomlKey(sample, "theme", tomlStr("default_white"))
    check "# Top comment" in u1
    check "theme = \"default_white\" # keep my inline comment" in u1
    check "# wrap preference" in u1
    check "wordWrap = \"off\" # inline wrap note" in u1

    let u2 = updateTomlKey(u1, "editor.wordWrapColumn", tomlInt(100))
    check "wordWrapColumn = 100" in u2
    check "theme = \"default_white\" # keep my inline comment" in u2

    # Insert new key into existing table
    let u3 = updateTomlKey(u2, "editor.tabSize", tomlInt(2))
    let p3 = parseTomlConfig(u3)
    check p3.ok
    check p3.values["editor.tabSize"].asInt() == 2
    check p3.values["editor.gutter.style"].asString() == "rail"

    # Insert key into a brand-new nested table
    let u4 = updateTomlKey(u3, "agentHarbor.agentArgs",
                           tomlStringArray(["--fast", "--json"]))
    let p4 = parseTomlConfig(u4)
    check p4.ok
    check p4.values["agentHarbor.agentArgs"].asStringSeq() == @["--fast", "--json"]
    check "# Top comment" in u4

  test "malformed TOML reports exact line and descriptive error":
    let badQuote = "theme = \"unclosed\n"
    let r1 = parseTomlConfig(badQuote)
    check not r1.ok
    check r1.errorLine == 1
    check "unterminated" in r1.errorMessage

    let badHeader = "theme = \"default_dark\"\n[editor\nwordWrap = \"on\"\n"
    let r2 = parseTomlConfig(badHeader)
    check not r2.ok
    check r2.errorLine == 2

    let dupKey = "[editor]\ntabSize = 4\ntabSize = 2\n"
    let r3 = parseTomlConfig(dupKey)
    check not r3.ok
    check r3.errorLine == 3
    check "duplicate" in r3.errorMessage

    let badUnquoted = "[editor]\nwordWrap = on\n"
    let r4 = parseTomlConfig(badUnquoted)
    check not r4.ok
    check r4.errorLine == 2

  test "legacy .config.yaml converts cleanly to valid TOML":
    let converted = yamlConfigToToml(ShippedYaml)
    let parsed = parseTomlConfig(converted)
    check parsed.ok
    let cfg = parseConfigToml(converted)
    check cfg.theme == "default_dark"
    check cfg.editor.wordWrap == "off"
    check cfg.editor.gutter.style == "rail"
    check cfg.editor.scrollbar.overviewRuler.lanes == 3
    check cfg.editor.statusBar.visible == true
    check cfg.window.width == 1900

  test "host config_file migrates legacy YAML, preserves symlinks, and reloads external edits":
    let tmp = getTempDir() / ("ct-toml-test-" & $getCurrentProcessId())
    createDir(tmp / "dotfiles")
    defer: removeDir(tmp)

    # 1. Legacy .config.yaml migration
    let legacyYaml = tmp / ".config.yaml"
    writeFile(legacyYaml, "theme: \"default_white\"\neditor:\n  wordWrap: \"on\"\n  wordWrapColumn: 92\n")
    let tomlPath = tmp / "config.toml"
    var w = loadOrInitConfigFile(tomlPath, legacyYaml)
    check w.migratedFromYaml
    check fileExists(tomlPath)
    let p = parseTomlConfig(w.lastText)
    check p.ok
    check p.values["theme"].asString() == "default_white"
    check p.values["editor.wordWrap"].asString() == "on"
    check p.values["editor.wordWrapColumn"].asInt() == 92

    # 2. Comment-preserving write through a symlink (Stow dotfiles contract)
    let dotTarget = tmp / "dotfiles" / "config.toml"
    writeFile(dotTarget, "# User dotfiles header\ntheme = \"default_dark\"\n\n[editor]\ntabSize = 4\n")
    let linkPath = tmp / "linked_config.toml"
    createSymlink(dotTarget, linkPath)
    var wLink = loadOrInitConfigFile(linkPath)
    check wLink.exists
    let res = wLink.writeTomlConfigKey("editor.tabSize", tomlInt(2))
    check res.ok
    check symlinkExists(linkPath)
    let onDisk = readFile(dotTarget)
    check "# User dotfiles header" in onDisk
    check "tabSize = 2" in onDisk

    # 3. External edit detection & live reload
    check not wLink.hasExternalChange()
    writeFile(dotTarget, onDisk.replace("default_dark", "default_white"))
    check wLink.hasExternalChange()
    let rel = wLink.reloadConfigFile()
    check rel.changed
    let pRel = parseTomlConfig(rel.text)
    check pRel.ok
    check pRel.values["theme"].asString() == "default_white"
