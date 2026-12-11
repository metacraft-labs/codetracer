## plugin_package_test.nim — the suite for `plugin_model/package.nim`: a
## plugin PACKAGE, one `plugin.json` that lists one or more plugins and the
## program (or WebAssembly module) that hosts them.
##
## What it covers, each through the module's public API:
##
##   1. The document: `isPackageDocument`, and the parts of a package that
##      must be readable (`package`, `host`, a non-empty `plugins`).
##   2. Identity: `idBelongsTo`, a plugin id outside the package's namespace,
##      one plugin listed twice, and a package installed under another name.
##   3. The host: a native program inside the component directory, a WASM
##      module that is a `.wasm` file, and WASM plugins with no grants.
##   4. Native means `process`: the program is added to each plugin's declared
##      `executables`, and a plugin that does not declare `process` is refused
##      rather than given it.
##   5. Per-plugin declarations: no native views, key bindings, the reason a
##      plugin that captures the window's input must give, and the settings
##      schema with `validateSettings`.
##   6. `wrapSingleManifest`: a one-plugin `plugin.json` from before packages.
##   7. `isOk` and `allErrors`: a package is usable only when it and every
##      plugin in it are.
##
## ## NO MOCKS
##
## There is nothing to mock. The subject is a set of pure functions over JSON
## text: every input below is a `plugin.json` written in the test, the same
## bytes an author would ship. Nothing here reads a file, starts a process or
## looks at a clock. Loading a real package into a running host is the
## business of `src/frontend/viewmodel/tests/unit/test_plugin_process_host.nim`.
##
## ## ASSERTION HELPERS ARE TEMPLATES
##
## `unittest.check` inside a plain `proc` does not fail the test that called
## it, so every assertion goes through the `ck` template. The `proc`s and
## `func`s below only build inputs or summarise results, and assert nothing.
## A whole-run check after the last test compares the number of assertions
## made with `ExpectedAssertions`, so a test that stopped early cannot pass.
##
## Compile and run:
##   nim c -r src/common/plugin_package_test.nim

import std/[json, strutils, unittest]
import assertion_tally

import ./plugin_model

const ExpectedAssertions = 149
  ## Written from a run, and asserted against the tally at the end of the file.
  ## `ci/lib/run-nim-test-lane.sh` reads this name.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

const
  Package = "acme-tools"
    ## The package's name, and the component it is installed as.
  Program = "bin/acme-tools-plugins"
    ## The native program that hosts every plugin of the package, relative to
    ## the component directory.
  ProgramName = "acme-tools-plugins"
    ## The program's file name: what a plugin's `executables` must name for
    ## its `process` grant to cover running it.
  Statement = "a native plugin runs with the user's authority; this one " &
              "keeps what it reads on this machine"
    ## A trace-egress statement long enough to count as one.

proc nativePlugin(id: string): JsonNode =
  ## The smallest plugin a native package accepts: it declares `process` and
  ## the acknowledged trace-egress grant `process` needs, and no
  ## `executables`, because the package supplies the program that hosts it.
  %*{"id": id, "version": "1.0.0", "capabilities": ["process"],
     "traceEgress": {"acknowledged": true, "statement": Statement}}

proc wasmPlugin(id: string): JsonNode =
  ## A plugin of a WASM package that declares no grant at all.
  %*{"id": id, "version": "1.0.0"}

proc nativeHost(executable = Program): JsonNode =
  %*{"kind": "native", "executable": executable}

proc wasmHost(module: string): JsonNode =
  %*{"kind": "wasm", "module": module}

proc packageText(plugins: seq[JsonNode]; host = nativeHost();
                 name = Package): string =
  $(%*{"package": name, "host": host, "plugins": plugins})

proc readPackage(text: string; component = Package): PluginPackage =
  parsePluginPackage(text, "plugin.json", component)

proc readPlugins(plugins: seq[JsonNode]): PluginPackage =
  readPackage(packageText(plugins))

func codes(errors: seq[PluginError]): seq[PluginErrorCode] =
  ## The codes of `errors`, in order.
  for e in errors: result.add e.code

func raisedFor(errors: seq[PluginError]; code: PluginErrorCode): seq[PluginId] =
  ## The plugin named by each error with `code`: one entry per such error.
  for e in errors:
    if e.code == code: result.add e.plugin

# ---------------------------------------------------------------------------
# 1. The document
# ---------------------------------------------------------------------------

suite "a plugin package: the document":

  # A `plugin.json` is a package when it lists `plugins`; a one-plugin
  # manifest from before packages is not one.
  test "a plugin.json is a package when it lists its plugins":
    ck isPackageDocument(parseJson(packageText(@[nativePlugin("acme-tools.metrics")])))
    ck not isPackageDocument(nativePlugin("acme-tools"))
    ck not isPackageDocument(parseJson("[]"))

  # The package's name, its host and every plugin it lists, in the order it
  # lists them.
  test "a native package reads every plugin it lists, in order":
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"),
                            nativePlugin("acme-tools.flame")])
    ck pkg.errors.len == 0
    ck pkg.allErrors.len == 0
    ck pkg.isOk
    ck pkg.name == Package
    ck pkg.hostKind == phkNative
    ck pkg.executable == Program
    ck pkg.pluginIds == @["acme-tools.metrics", "acme-tools.flame"]

  # A package lists ONE OR MORE plugins; an empty list is refused rather than
  # read as a package that loads nothing.
  test "a package that lists no plugins is refused":
    let pkg = readPackage($(%*{"package": Package, "host": nativeHost(),
                               "plugins": []}))
    ck pkg.errors.codes == @[pecBadPackage]
    ck pkg.pluginIds.len == 0
    ck not pkg.isOk

  # A package whose `package`, `host` or `plugins` cannot be read is refused
  # as a bad package; text that is not JSON is a malformed manifest.
  test "each unreadable part of a package is refused":
    let plugins = @[nativePlugin("acme-tools.metrics")]
    let rows = [
      $(%*{"host": nativeHost(), "plugins": plugins}),
      $(%*{"package": Package, "plugins": plugins}),
      $(%*{"package": Package, "host": {"kind": "container",
                                        "executable": Program},
           "plugins": plugins}),
      $(%*{"package": Package, "host": {"kind": "native"},
           "plugins": plugins}),
      $(%*{"package": Package, "host": nativeHost(),
           "plugins": {"acme-tools.metrics": {}}}),
      $nativePlugin("acme-tools")]
    for text in rows:
      checkpoint("plugin.json: " & text)
      let pkg = readPackage(text)
      ck pecBadPackage in pkg.errors.codes
      ck not pkg.isOk
    let broken = readPackage("{\"package\": ")
    ck broken.errors.codes == @[pecMalformedManifest]
    ck not broken.isOk

# ---------------------------------------------------------------------------
# 2. Identity
# ---------------------------------------------------------------------------

suite "a plugin package: identity":

  # Each plugin id is the package's name (a one-plugin package) or
  # `<package>.<local-name>`. A local name is not empty, and a longer name
  # that merely starts with the package's is another namespace.
  test "a plugin id is the package's name or <package>.<name>, nothing else":
    ck idBelongsTo("acme-tools", "acme-tools")
    ck idBelongsTo("acme-tools.metrics", "acme-tools")
    ck not idBelongsTo("acme-tools.", "acme-tools")
    ck not idBelongsTo("acme-toolsmetrics", "acme-tools")
    ck not idBelongsTo("acme-tools-metrics", "acme-tools")
    ck not idBelongsTo("other.metrics", "acme-tools")
    ck not idBelongsTo("acme", "acme-tools")

  # The same rule, applied when the package is read: a plugin outside the
  # package's namespace is refused by name, and the plugin of a one-plugin
  # package may carry the package's own name.
  test "a plugin outside the package's namespace is refused, by name":
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"),
                            nativePlugin("other.flame")])
    ck pkg.errors.len == 0
    ck pkg.allErrors.raisedFor(pecPluginIdComponentMismatch) == @["other.flame"]
    ck not pkg.isOk
    let solo = readPlugins(@[nativePlugin("acme-tools")])
    ck solo.isOk
    ck solo.pluginIds == @["acme-tools"]

  # Two entries claiming one id would be one plugin enabled, configured and
  # blamed twice; the second is refused, naming the id.
  test "a plugin listed twice is refused, by name":
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"),
                            nativePlugin("acme-tools.flame"),
                            nativePlugin("acme-tools.metrics")])
    ck pkg.allErrors.raisedFor(pecDuplicatePlugin) == @["acme-tools.metrics"]
    ck not pkg.isOk

  # `package` is the component name it was installed as: `ct install`,
  # `ct uninstall` and `.ctrc` spell the component, so the two must agree.
  test "a package installed under another component's name is refused":
    let text = packageText(@[nativePlugin("acme-tools.metrics")])
    ck readPackage(text, "acme-tools").isOk
    let elsewhere = readPackage(text, "acme-tools-fork")
    ck elsewhere.errors.codes == @[pecBadPackage]
    ck not elsewhere.isOk

# ---------------------------------------------------------------------------
# 3. The host
# ---------------------------------------------------------------------------

suite "a plugin package: the host":

  # The program is part of the package: its path is relative to the component
  # directory. A path that climbs out of it, or an absolute one, could name
  # any program on the machine, and is refused.
  test "the native program is a path inside the component":
    for exe in ["../elsewhere/acme-tools-plugins",
                "bin/../../acme-tools-plugins",
                "/usr/local/bin/acme-tools-plugins"]:
      checkpoint("host.executable: " & exe)
      let pkg = readPackage(packageText(@[nativePlugin("acme-tools.metrics")],
                                        host = nativeHost(exe)))
      ck pkg.errors.codes == @[pecBadPackage]
      ck not pkg.isOk
    let inside = readPackage(packageText(@[nativePlugin("acme-tools.metrics")],
                                         host = nativeHost(Program)))
    ck inside.isOk

  # A WASM package names one module that CodeTracer's own host loads, and a
  # WASM plugin declares only the grants it uses, possibly none. The module
  # is not an executable the plugin runs, so it is not added to the
  # plugin's `executables`.
  test "a WASM package's plugins may declare no grants at all":
    let pkg = readPackage(packageText(@[wasmPlugin("acme-tools.watch")],
                                      host = wasmHost("plugin.wasm")))
    ck pkg.isOk
    ck pkg.hostKind == phkWasm
    ck pkg.executable == "plugin.wasm"
    ck pkg.plugins[0].parsed.manifest.grants.executables.len == 0

  # `host.module` names a WebAssembly module, a `.wasm` file. A suffix names
  # the file's type whatever its case, so `Plugin.WASM` is such a module as
  # much as `plugin.wasm` is; a file with another suffix, or none, is not.
  test "the WASM module is a .wasm file, whatever the case of its suffix":
    for module in ["plugin.wasm", "Plugin.WASM", "plugin.Wasm"]:
      checkpoint("host.module: " & module)
      ck readPackage(packageText(@[wasmPlugin("acme-tools.watch")],
                                 host = wasmHost(module))).isOk
    for module in ["plugin.js", "plugin"]:
      checkpoint("host.module: " & module)
      let pkg = readPackage(packageText(@[wasmPlugin("acme-tools.watch")],
                                        host = wasmHost(module)))
      ck pkg.errors.codes == @[pecBadPackage]

# ---------------------------------------------------------------------------
# 4. Native means `process`
# ---------------------------------------------------------------------------

suite "a plugin package: a native plugin declares process":

  # Running the package's program is exactly what `process` covers, so the
  # program is added to each plugin's declared `executables` and a manifest
  # does not have to name it. A plugin's own declarations are kept, and the
  # plugin's manifest text, which the host registers, carries the same set.
  test "the program is added to the executables each plugin declares":
    var history = nativePlugin("acme-tools.history")
    history["executables"] = %*["git"]
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"), history])
    ck pkg.isOk
    ck pkg.plugins[0].parsed.manifest.grants.executables == @[ProgramName]
    let declared = pkg.plugins[1].parsed.manifest.grants.executables
    ck declared.len == 2
    ck "git" in declared
    ck ProgramName in declared
    let registered = parseManifest(pkg.plugins[0].text, "plugin.json")
    ck registered.isOk
    ck registered.manifest.grants.executables == @[ProgramName]

  # A native program runs with the user's full authority, so every plugin of
  # a native package must DECLARE `process`; another capability does not
  # stand in for it, and the host does not infer it.
  test "a native plugin that does not declare process is refused, not given it":
    let traceOnly = %*{"id": "acme-tools.flame", "version": "1.0.0",
                       "capabilities": ["trace"]}
    let undeclared = %*{"id": "acme-tools.quiet", "version": "1.0.0"}
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"), traceOnly,
                            undeclared])
    ck pkg.errors.len == 0
    ck pkg.allErrors.raisedFor(pecNativeWithoutProcess) ==
       @["acme-tools.flame", "acme-tools.quiet"]
    ck capProcess notin pkg.plugins[1].parsed.manifest.capabilities
    ck capProcess notin pkg.plugins[2].parsed.manifest.capabilities
    ck not pkg.isOk

# ---------------------------------------------------------------------------
# 5. What each plugin declares
# ---------------------------------------------------------------------------

suite "a plugin package: views, keys and window input":

  # A plugin composes the shared view vocabulary; native views are drawn only
  # by CodeTracer itself, so a surface declaring `nativeViews` is refused.
  test "a plugin may not declare a native view":
    var metrics = nativePlugin("acme-tools.metrics")
    metrics["contributes"] = %*{"pane": [{"id": "overview", "title": "Metrics",
                                          "views": ["Tree"],
                                          "nativeViews": ["terminal"]}]}
    let pkg = readPlugins(@[metrics])
    ck pkg.allErrors.raisedFor(pecNativeViewRefused) == @["acme-tools.metrics"]
    ck not pkg.isOk
    metrics["contributes"]["pane"][0].delete("nativeViews")
    ck readPlugins(@[metrics]).isOk

  # Key bindings bind keys to the plugin's own operations: a key bound to a
  # command the plugin does not contribute is refused, naming the plugin,
  # rather than being a key that silently does nothing.
  test "a key may be bound only to a command the plugin contributes":
    var metrics = nativePlugin("acme-tools.metrics")
    metrics["contributes"] = %*{"command": [{"id": "metrics.step",
                                             "title": "Metrics: Step"}]}
    metrics["keybindings"] = %*[{"key": "ctrl+alt+m", "command": "metrics.step"}]
    ck readPlugins(@[metrics]).isOk
    metrics["keybindings"].add %*{"key": "ctrl+alt+n",
                                  "command": "metrics.missing"}
    let pkg = readPlugins(@[metrics])
    ck pkg.allErrors.raisedFor(pecUnknownCommand) == @["acme-tools.metrics"]
    ck not pkg.isOk

  # A binding is read per plugin with its command and its `when` clause. Its
  # scope is the window or a surface; one that names no surface is the
  # window's. The modifiers' spelling does not matter, but a bare letter's
  # case does: `J` is Shift+j and does not take `j`.
  test "a binding is read with its command, its when clause and its scope":
    var metrics = nativePlugin("acme-tools.metrics")
    metrics["contributes"] = %*{
      "pane": [{"id": "overview", "title": "Metrics", "views": ["Tree"]}],
      "command": [{"id": "metrics.step"}, {"id": "metrics.count"}]}
    metrics["keybindings"] = %*[
      {"key": "Ctrl+Alt+K", "command": "metrics.step",
       "when": "plugin.acme-tools.metrics.ready"},
      {"key": "ctrl+alt+k", "command": "metrics.step", "scope": "overview"},
      {"key": "J", "command": "metrics.count", "scope": "window"},
      {"key": "j", "command": "metrics.count", "scope": "window"}]
    let pkg = readPlugins(@[metrics])
    ck pkg.isOk
    let b = pkg.plugins[0].bindings
    ck b.len == 4
    ck b[0].op == "metrics.step"
    ck b[0].whenClause == "plugin.acme-tools.metrics.ready"
    ck b[0].scope == "window"
    ck b[1].scope == "overview"
    ck b[0].key == b[1].key
    ck b[2].key != b[3].key

  # A plugin whose modal layer takes the whole window's keys says so with
  # `{"reason": "…"}`, and the grant screen shows the reason, so a capture
  # without one is refused, naming the plugin.
  test "a plugin that captures the window's input must say why":
    for capture in [%true, %*{}, %*{"reason": ""}]:
      checkpoint("capturesWindowInput: " & $capture)
      var jump = nativePlugin("acme-tools.jump")
      jump["capturesWindowInput"] = capture
      let pkg = readPlugins(@[jump])
      ck pkg.allErrors.raisedFor(pecMissingField) == @["acme-tools.jump"]
      ck not pkg.isOk
    const Reason = "jump mode numbers the calls and takes every key until q"
    var jump = nativePlugin("acme-tools.jump")
    jump["capturesWindowInput"] = %*{"reason": Reason}
    let pkg = readPlugins(@[jump])
    ck pkg.isOk
    ck pkg.plugins[0].capturesWindowInput
    ck pkg.plugins[0].capturesWindowInputReason == Reason
    var calm = nativePlugin("acme-tools.calm")
    calm["capturesWindowInput"] = %false
    let still = readPlugins(@[calm])
    ck still.isOk
    ck not still.plugins[0].capturesWindowInput

# ---------------------------------------------------------------------------
# 6. Settings
# ---------------------------------------------------------------------------

proc settingsPackage(): PluginPackage =
  ## One plugin declaring a setting of each JSON schema type, four of them
  ## with a default.
  var metrics = nativePlugin("acme-tools.metrics")
  metrics["settings"] = %*{"type": "object", "properties": {
    "label": {"type": "string", "default": "metrics"},
    "verbose": {"type": "boolean", "default": false},
    "depth": {"type": "integer", "default": 3},
    "ratio": {"type": "number", "default": 0.5},
    "filter": {"type": "object"},
    "columns": {"type": "array"}}}
  readPlugins(@[metrics])

proc defaultSettings(): JsonNode =
  %*{"label": "metrics", "verbose": false, "depth": 3, "ratio": 0.5}

suite "a plugin package: settings":

  # The effective settings start with every declared setting at its default,
  # whether the user gave nothing or an empty object.
  test "every declared setting starts at its default":
    let pkg = settingsPackage()
    ck pkg.isOk
    let pp = pkg.plugins[0]
    var problems: seq[PluginError]
    ck validateSettings(pp, nil, problems) == defaultSettings()
    ck validateSettings(pp, newJObject(), problems) == defaultSettings()
    ck problems.len == 0

  # The user's values replace the defaults when the schema accepts them, by
  # the JSON schema type each setting names. A `number` is any number,
  # integers included.
  test "a value of the type the schema names replaces the default":
    let pkg = settingsPackage()
    ck pkg.isOk
    let given = %*{"label": "flame", "verbose": true, "depth": 4,
                   "ratio": 2.5, "filter": {"lang": "nim"},
                   "columns": ["name", "value"]}
    var problems: seq[PluginError]
    ck validateSettings(pkg.plugins[0], given, problems) == given
    ck problems.len == 0
    let whole = validateSettings(pkg.plugins[0], %*{"ratio": 2}, problems)
    ck whole["ratio"] == %2
    ck whole["label"] == %"metrics"
    ck problems.len == 0

  # A value the schema does not accept, and a name the plugin does not
  # declare, is a problem naming the plugin and the setting, and the setting
  # keeps its default.
  test "a value of another type, or an undeclared name, is a problem":
    let pkg = settingsPackage()
    ck pkg.isOk
    let rows = [("label", %3), ("verbose", %"yes"), ("depth", %2.5),
                ("ratio", %"0.5"), ("filter", %*["nim"]), ("columns", %*{}),
                ("colour", %"red")]
    for (name, value) in rows:
      checkpoint("setting " & name & " = " & $value)
      var given = newJObject()
      given[name] = value
      var problems: seq[PluginError]
      let effective = validateSettings(pkg.plugins[0], given, problems)
      ck problems.raisedFor(pecBadSetting) == @["acme-tools.metrics"]
      ck renderAll(problems).contains(name)
      ck effective == defaultSettings()

  # A setting the schema gives no readable type cannot be validated, so the
  # plugin declaring it is refused when the package is read, naming it.
  test "a setting with no readable type is refused":
    for spec in [%*{"default": "x"}, %*{"type": "date"}]:
      checkpoint("setting spec: " & $spec)
      var metrics = nativePlugin("acme-tools.metrics")
      metrics["settings"] = %*{"type": "object",
                               "properties": {"when": spec}}
      let pkg = readPlugins(@[metrics])
      ck pkg.allErrors.raisedFor(pecBadSetting) == @["acme-tools.metrics"]
      ck not pkg.isOk

# ---------------------------------------------------------------------------
# 7. A one-plugin plugin.json from before packages
# ---------------------------------------------------------------------------

suite "a plugin package: a single manifest, wrapped":

  # Given the executable that hosts it, a one-plugin `plugin.json` is read as
  # a one-plugin native package named after its component, and the program
  # is added to its executables as for any native plugin.
  test "a one-plugin manifest is read as a one-plugin native package":
    let pkg = wrapSingleManifest($nativePlugin("demo-plugin"), "plugin.json",
                                 "demo-plugin", "bin/demo-plugin")
    ck pkg.isOk
    ck pkg.name == "demo-plugin"
    ck pkg.hostKind == phkNative
    ck pkg.executable == "bin/demo-plugin"
    ck pkg.pluginIds == @["demo-plugin"]
    ck pkg.plugins[0].parsed.manifest.grants.executables == @["demo-plugin"]

  # Every rule of a package holds for the wrapped manifest, and text that is
  # not JSON is refused, naming the component.
  test "a wrapped manifest is held to the package's rules":
    let stranger = wrapSingleManifest($nativePlugin("other-plugin"),
                                      "plugin.json", "demo-plugin",
                                      "bin/demo-plugin")
    ck stranger.allErrors.raisedFor(pecPluginIdComponentMismatch) ==
       @["other-plugin"]
    ck not stranger.isOk
    let broken = wrapSingleManifest("{\"id\": ", "plugin.json", "demo-plugin",
                                    "bin/demo-plugin")
    ck broken.errors.raisedFor(pecMalformedManifest) == @["demo-plugin"]
    ck not broken.isOk

# ---------------------------------------------------------------------------
# 8. isOk and allErrors
# ---------------------------------------------------------------------------

suite "a plugin package: usable only when every plugin is":

  # A package is usable only when it has no problem of its own AND every
  # plugin in it parsed cleanly; `allErrors` reports both kinds together.
  test "a plugin's own refusal makes the package unusable":
    var flame = nativePlugin("acme-tools.flame")
    flame["version"] = %"one"
    let pkg = readPlugins(@[nativePlugin("acme-tools.metrics"), flame])
    ck pkg.errors.len == 0
    ck pkg.allErrors.codes == @[pecBadVersion]
    ck not pkg.isOk
    let both = readPackage(packageText(@[nativePlugin("acme-tools.metrics"),
                                         flame]), "acme-tools-fork")
    ck pecBadPackage in both.allErrors.codes
    ck pecBadVersion in both.allErrors.codes
    ck not both.isOk

# ---------------------------------------------------------------------------

whenEveryTestRan "the tally":
  check countedAssertions == ExpectedAssertions
