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
  the desktop and for a browser served by `ct host` alike (the
  process that loads the configuration applies it).

The renderer is chosen once per window, when its layout is set up. If the
native renderer cannot draw the layout the window would open with (a pane it
cannot mount yet, such as a plugin's), the window uses GoldenLayout and the
log says why; it is never left blank or drawn differently.

## What the native renderer does today

The layout the desktop would hand GoldenLayout is read into the core's tree
and drawn with GoldenLayout's own elements, `lm_*` classes and inline sizes,
with GoldenLayout's own size arithmetic, so the stylesheets style both
renderers the same way and the two draw the same pixels. Each pane is mounted
through the same mount GoldenLayout's registrations use, and panes opened
later — the editor's files — go where GoldenLayout would put them. It follows
the window's size, updating the elements in place. The auto-hide edge strips
and the docked panes of the shared default are set up as on the GoldenLayout
path.

Tabs work as GoldenLayout's do: a click activates a tab and focuses its pane,
the close button closes it, the tab before it (or after the first) becomes
active, and emptied stacks and containers fold by GoldenLayout's rules. The
overflow rule is GoldenLayout's too; on the desktop it never moves a tab,
since the tabs shrink to share their strip, and the button that would open the
overflow list is removed on both renderers. The tab's right-click menu lists GoldenLayout's entries; Close
works, and pinning, maximising and sending a pane to another window report
that they come later. Code that calls GoldenLayout's API on a pane (its parent
stack, `setActiveContentItem`, `remove`, `setTitle`) gets a GoldenLayout-shaped
item from the native renderer.

A tab can be dragged as on GoldenLayout: after the pointer moves 10 px (or
after 1800 ms held), the tab leaves the layout, which reflows, and its pane
follows the pointer in GoldenLayout's drag proxy; the drop indicator and the
tab-drop placeholder show where it would land, decided by the core's port of
GoldenLayout's hit-testing with GoldenLayout's own zones; and the release puts
it there by GoldenLayout's rules — into a strip at an index (which reorders a
strip too), beside a stack, into a new row or column, or on a side of the
whole layout.

A splitter can be dragged as on GoldenLayout: after the pointer moves 10 px
(or after 1800 ms held) only the splitter follows it, held within
GoldenLayout's limits — each side keeps its own children's minimum sizes:
200 px per tab, the minimum the desktop gives every pane (in a row and in a
column alike), and GoldenLayout's default for each container nested in it
(10 px across a row, nothing down a column) — and the release gives
the two panes either side their new sizes, in the ratio of the pixels either
side of where it was let go. Double-clicking a splitter does nothing on
either renderer.

A pane is pinned to an edge strip as on GoldenLayout: with its tab's pin
button (to the left), through its tab menu's Pin entries, or by dragging its
tab to within 40 px of the window's left, right or bottom edge. That drag
first drops the tab where the layout's own drop zones put it and then pins
it from there, as GoldenLayout's path does, so the neighbour it was dropped
beside keeps the size that drop left it. Unpinning puts the pane back where
GoldenLayout's `addItem` puts it: at the start of the top row for a pane
pinned to the left, at the end otherwise (in a top stack, as a tab there).
The docked panels and the hover overlay work on both renderers, and the
layout is resized only where GoldenLayout's is (`updateSize`: a window
resize, a font change, the auto-hide docks one frame after they open or
close and again 200 ms later), so while a docked panel slides in the layout
keeps its size and then takes the new one, on both.

Not yet, and each comes measured against GoldenLayout: popouts, zoom and the
layout gestures, saving the arrangement (a pin or an unpin is not saved with
the layout yet; the strips' own state is, on both renderers), the
side-panel toggle (Ctrl+B) and Reset Layout's unpinning.

## How it is built

| Piece | Where |
|---|---|
| The setting | `src/common/config.nim` (`layoutRenderer`), `src/frontend/ui/layout_renderer_flag.nim`; the environment variable is applied by `src/frontend/index/config.nim` (`loadConfig`) |
| The frame as a value: GoldenLayout's elements, classes and pixel boxes for a layout tree | `src/frontend/view_vocabulary/dock_dom_frame.nim` |
| The DOM writer, the tabs and the panes' GoldenLayout-shaped items | `src/frontend/ui/native_dock.nim`; the one fork is in `ui/layout.initLayout`, the placement of panes opened later in `utils.openLayoutTab` |
| GoldenLayout's activate, close, drop and splitter rules on the core's tree; the pin and unpin hooks are in `ui/layout.nim` and `ui/auto_hide.nim` | `src/frontend/view_vocabulary/dock_tree_ops.nim` |
| Headless tests (C and JS) | `src/frontend/viewmodel/tests/unit/test_dock_dom_frame.nim`, `test_dock_tree_ops.nim`, `test_layout_renderer_flag.nim` (JS) |
| The two renderers side by side, in Electron and in Chromium through `ct host` | `src/tests/gui/tests/layout/native-renderer-skeleton.spec.ts`, `native-renderer-tabs.spec.ts`, `native-renderer-drag.spec.ts`, `native-renderer-splitters.spec.ts`, `native-renderer-auto-hide.spec.ts` (shared helpers in `src/tests/gui/lib/layout-renderer-parity.ts`) |

## Performance

The native renderer must not be slower than GoldenLayout. The comparison runs
the same scripted scenarios on both renderers in interleaved pairs on one
machine and judges paired ratios against a 5% limit. What it judges is counts
of work, not time: how many layouts and style recalculations Blink ran
(`Performance.getMetrics` LayoutCount and RecalcStyleCount), how many paints
the trace saw, and the DOM's node count. All of them are read from outside
the app through the DevTools protocol, so neither renderer carries any code
for the measurement. Times are measured and reported beside them but not
judged: the main thread's CPU time in script, layout, style and paint (the
trace's thread clock), wall-clock times, event latencies, frame times and the
long-task count and time. On a busy machine two runs of the same renderer
differ by 15-50% in wall time, and by more than 5% even in CPU time. The heap
is reported too.

| Piece | Where |
|---|---|
| One sample (one renderer, one fresh Electron) | `src/tests/gui/tests/benchmarks/layout-renderer/layout-renderer-perf.spec.ts` |
| The pairs (A B, B A, …) and the comparison | `ci/perf/layout-renderer-pairs.sh` |
| Ratios, bootstrap intervals, verdicts, JSON and HTML | `ci/perf/layout-renderer-compare.py`, checked by `ci/perf/layout-renderer-compare-test.sh` |
| The bench panes of the stress layout | `src/frontend/ui/layout_bench_pane.nim` |
| The core's own cost, without a renderer | `src/frontend/viewmodel/benchmarks/layout_core_bench.nim` |

Two layouts are measured, each into its own directory: `default`, the shared
default with its real panes, and `stress`, 60 fixed-content bench panes in
nested stacks, planted as the saved layout both renderers load. A scenario a
renderer cannot perform yet is reported as baseline only, never left out.

`ci/perf/layout-renderer-pairs.sh <dir> 15 goldenlayout goldenlayout <layout>`
is the A/A calibration: it measures how much two runs of the same renderer
differ on this machine, which is the noise any tolerance has to sit above, and
it is GoldenLayout's baseline.
