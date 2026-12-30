## test_layout_renderer_flag.nim — **which renderer draws the desktop's
## docking layout: the `layoutRenderer` setting and its per-launch override.**
##
## Run (JavaScript only: the configuration is the JavaScript object the
## desktop's YAML loader builds, and the flag reads it as one):
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_layout_renderer_flag.nim
##
## What it asserts, against the real `ui/layout_renderer_flag`:
##
##   1. The default is GoldenLayout: `default_config.yaml` (the file copied to
##      a user's configuration at first launch) says `goldenlayout`, and so
##      does `common/config.nim`'s default.
##   2. A configuration without the key (written before it existed) and a
##      configuration with an unknown value both draw GoldenLayout; only the
##      exact value `native` draws the native renderer.
##   3. `CODETRACER_LAYOUT_RENDERER` (applied by `index/config.loadConfig`
##      through `applyLayoutRendererOverride`) replaces the setting for one
##      launch in either direction, and an unset or unknown value leaves it
##      alone.
##
## No mocks: the configurations are plain objects of the shape the YAML
## loader returns.

import std/[jsffi, strutils, unittest]

import ../../../types
import ../../../ui/layout_renderer_flag

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc configOf(fields: JsObject): Config = cast[Config](fields)

const defaultConfigYaml = staticRead("../../../../config/default_config.yaml")
const commonConfig = staticRead("../../../../common/config.nim")

suite "layoutRenderer":
  test "the default is goldenlayout, in the shipped file and in the schema":
    var lines: seq[string] = @[]
    # A `let` copy first: on the JS backend a loop over the const itself
    # re-materialises the whole string at every step (ci/test/js-const-iteration-test.sh).
    let configYaml = defaultConfigYaml
    for line in configYaml.splitLines:
      if line.startsWith("layoutRenderer:"): lines.add line
    ck lines == @["layoutRenderer: goldenlayout"]
    ck "layoutRenderer* {.defaultVal: \"goldenlayout\".}" in commonConfig

  test "a configuration without the key draws GoldenLayout":
    let c = configOf(js{sharedEditor: true})
    ck not layoutRendererNative(c)
    ck not layoutRendererNative(nil)

  test "only the exact value native draws the native renderer":
    ck layoutRendererNative(configOf(js{layoutRenderer: cstring"native"}))
    ck not layoutRendererNative(configOf(js{layoutRenderer: cstring"goldenlayout"}))
    for other in [cstring"Native", cstring"gl", cstring"", cstring"native "]:
      ck not layoutRendererNative(configOf(js{layoutRenderer: other}))
    ck not layoutRendererNative(configOf(js{layoutRenderer: 1}))

  test "the environment variable overrides the setting for one launch":
    let a = configOf(js{layoutRenderer: cstring"goldenlayout"})
    applyLayoutRendererOverride(a, cstring"native")
    ck layoutRendererNative(a)
    let b = configOf(js{layoutRenderer: cstring"native"})
    applyLayoutRendererOverride(b, cstring"goldenlayout")
    ck not layoutRendererNative(b)
    let older = configOf(js{sharedEditor: true})
    applyLayoutRendererOverride(older, cstring"native")
    ck layoutRendererNative(older)

  test "an unset or unknown environment value leaves the setting alone":
    let a = configOf(js{layoutRenderer: cstring"native"})
    var unset: cstring
    {.emit: [unset, " = undefined;"].}
    applyLayoutRendererOverride(a, unset)
    ck layoutRendererNative(a)
    applyLayoutRendererOverride(a, cstring"1")
    ck layoutRendererNative(a)
    let b = configOf(js{layoutRenderer: cstring"goldenlayout"})
    applyLayoutRendererOverride(b, cstring"NATIVE")
    ck not layoutRendererNative(b)

echo "CHECKS: ", CHECKS
