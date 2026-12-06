## ui/layout_renderer_flag.nim — what the desktop draws its docking layout with.
##
## The setting `layoutRenderer` (`common/config.nim`; `goldenlayout` by
## default) chooses between GoldenLayout and the shared docking core's own DOM
## renderer (`ui/native_dock`). `CODETRACER_LAYOUT_RENDERER=native` /
## `=goldenlayout` overrides it for one launch; `index/config.loadConfig`
## applies it, beside `CODETRACER_SHARED_EDITOR`, so the override reaches the
## desktop and a browser served by `ct host` / `ct serve` alike.
##
## It is read once per window, by `layout.initLayout`: the layout owns every
## pane's host element, so a running window does not switch. Nothing else
## reads the key, so the two code paths have exactly one place where they
## fork.

import ../types

const
  LayoutRendererGoldenLayout* = "goldenlayout"
  LayoutRendererNative* = "native"

var reportedUnknown = false

proc configuredLayoutRenderer(config: Config): string =
  ## `native` only when the configuration says exactly that. A configuration
  ## without the key (a file written before it existed) gets GoldenLayout; so
  ## does any other value, which is reported once.
  if config.isNil: return LayoutRendererGoldenLayout
  var value: cstring = ""
  {.emit: [value, " = (typeof ", config, ".layoutRenderer === 'string') ? ",
    config, ".layoutRenderer : '';"].}
  if value == cstring(LayoutRendererNative):
    return LayoutRendererNative
  if value.len > 0 and value != cstring(LayoutRendererGoldenLayout) and
     not reportedUnknown:
    reportedUnknown = true
    {.emit: ["console.warn('layoutRenderer: unknown value \"' + ", value,
      " + '\"; using goldenlayout');"].}
  LayoutRendererGoldenLayout

proc applyLayoutRendererOverride*(config: Config; env: cstring) =
  ## `CODETRACER_LAYOUT_RENDERER`'s value `env` over the loaded configuration
  ## (`index/config.loadConfig`): `native` or `goldenlayout` replaces the
  ## setting for this launch; anything else, an unset variable included,
  ## leaves it alone.
  if config.isNil: return
  if env == cstring(LayoutRendererNative) or
     env == cstring(LayoutRendererGoldenLayout):
    config.layoutRenderer = env

proc layoutRendererNative*(config: Config): bool =
  ## Whether a layout set up now is drawn by the native renderer.
  configuredLayoutRenderer(config) == LayoutRendererNative
