# The desktop's native layout renderer — beside GoldenLayout

The desktop draws its docking layout (rows, columns, stacks, tab strips,
splitters, auto-hide docks, popouts) with GoldenLayout 2.6.0. The terminal,
GPUI and zgui front ends draw the same arrangement from the shared docking
core (`src/frontend/headless_app/`). The native renderer draws the desktop's
layout from that core too, so the desktop stops keeping a second arrangement
authority. It is built beside GoldenLayout, the way the shared editor was built
beside Monaco (`docs/shared-editor-parity.md`): two code paths behind one
setting, parity tests on both, and GoldenLayout stays the default until the
native renderer has matched it in look, behaviour and speed.

- `layoutRenderer: goldenlayout` (the default) or `native` in the
  configuration (`~/.config/codetracer/.config.yaml`); a configuration
  without the entry, or with any other value, draws GoldenLayout;
- `CODETRACER_LAYOUT_RENDERER=native` (or `=goldenlayout`) for one launch, on
  the desktop and for a browser served by `ct host` / `ct serve` alike (the
  process that loads the configuration applies it).

The renderer is chosen once per window, when its layout is set up. If the
native renderer cannot draw the layout the window would open with (a pane it
cannot mount yet, such as a plugin's), the window uses GoldenLayout and the
log says why; it is never left blank or drawn differently.

## What the native renderer does today

The skeleton. The layout the desktop would hand GoldenLayout is read into the
core's tree and drawn with GoldenLayout's own elements, `lm_*` classes and
inline sizes, with GoldenLayout's own size arithmetic, so the stylesheets style
both renderers the same way and the two draw the same pixels. Each pane is
mounted through the same mount GoldenLayout's registrations use, and panes
opened later — the editor's files — go where GoldenLayout would put them. It
follows the window's size, updating the elements in place. The auto-hide edge
strips and the docked panes of the shared default are set up as on the
GoldenLayout path.

Not yet, and each comes measured against GoldenLayout: switching, closing and
dragging tabs, dragging splitters, pinning and the auto-hide overlay, popouts,
zoom and the layout gestures, saving the arrangement.

## How it is built

| Piece | Where |
|---|---|
| The setting | `src/common/config.nim` (`layoutRenderer`), `src/frontend/ui/layout_renderer_flag.nim`; the environment variable is applied by `src/frontend/index/config.nim` (`loadConfig`) |
| The frame as a value: GoldenLayout's elements, classes and pixel boxes for a layout tree | `src/frontend/view_vocabulary/dock_dom_frame.nim` |
| The DOM writer and the pane placement | `src/frontend/ui/native_dock.nim`; the one fork is in `ui/layout.initLayout`, the placement of panes opened later in `utils.openLayoutTab` |
| Headless tests (C and JS) | `src/frontend/viewmodel/tests/unit/test_dock_dom_frame.nim`, `test_layout_renderer_flag.nim` (JS) |
| The two renderers side by side, in Electron and in Chromium through `ct host` | `src/tests/gui/tests/layout/native-renderer-skeleton.spec.ts` |
