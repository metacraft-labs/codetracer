---
title: Visual Replay for Graphical Apps
description: Record OpenGL and Vulkan applications with ct record --use-interpose, watch 1 FPS Live Preview, zoom and pan with aspect-ratio letterboxing, pick pixels, and debug shaders.
order: 4
kind: how-to
persona: P2
---
# Visual Replay for Graphical Apps

Record graphics API activity alongside native execution so you can inspect rendered frames, scrub draw calls, trace pixel history, and debug GLSL shaders directly inside CodeTracer.

## Recording a visual trace

Record your graphical application through the Multi-Core Recorder (MCR) interpose path:

```sh
ct record --use-interpose -o /tmp/demo-trace -- /path/to/program --args
```

For headless workstations or reproducible CI runs with OpenGL, force software rendering:

```sh
LIBGL_ALWAYS_SOFTWARE=1 ct record --use-interpose -o /tmp/demo-trace -- /path/to/program
```

`-o /tmp/demo-trace` creates the output directory and writes `/tmp/demo-trace/trace.ct`, a standard CTFS trace container holding both the native execution trace and the captured graphics stream.

## Opening a visual trace

Open the recorded directory or `.ct` container from the startup screen (**Open local trace**) or from the command line:

```sh
ct host --trace-path=/tmp/demo-trace/trace.ct
# Or open in the Desktop GUI:
ct replay --trace-folder=/tmp/demo-trace
```

CodeTracer detects the graphics stream automatically, extracts it into a temporary directory, starts `ct gfx-replay --http`, and opens the **Frame Viewer**, **Pixel History**, and **Shader Debug** panes.

## Live 1 FPS Preview and History Mode

When attached to a live graphical session, the **Frame Viewer** starts in **LIVE** preview mode:

- **Configurable Live Preview rate:** Defaults to **1 FPS** to keep capture overhead minimal, with toolbar choices for `Paused`, `0.5 FPS`, `1 FPS`, `2 FPS`, `5 FPS`, and `15 FPS`.
- **Automatic LIVE ↔ History transition:** Scrubbing backward on the unified 2-row 3-scrubber timeline (Coarse / Fine / Precision + nested Draw-Call scrubber) switches directly into **History** mode so you can inspect any past frame or individual draw call without flickering.

![Visual Replay Frame Viewer with Live 1 FPS preview and aspect-ratio-preserving viewport](/assets/img/visual_recordings/frame-viewer.png)

## Aspect-ratio letterboxing and spatial viewport controls

In History mode, spatial viewport controls let you inspect fine rendering artefacts cleanly without distorting the framebuffer:

- **Aspect-ratio-preserving scaling (`Fit` / `100%` / `-` / `+`):** `Fit` scales the captured framebuffer to the panel with black letterboxing or pillarboxing; `100%` snaps to native 1:1 source pixels; `-` and `+` step through spatial zoom levels from `0.25×` up to `8×` (`0.25`, `0.5`, `0.75`, `1.0`, `1.5`, `2.0`, `3.0`, `4.0`, `6.0`, `8.0`).
- **Separate spatial zoom vs. time Precision:** Spatial zoom scales the image viewport only and stays strictly independent of Row 2's Precision time-window slider.
- **Explicit Pan vs. Pixel Pick tools:** In History mode, switch between **Inspect Pixel** (clicking maps display coordinates back to exact native source-pixel coordinates, ignoring letterbox margins) and **Pan** (drag clamped cleanly to framebuffer bounds). In LIVE mode, pointer events pass through rather than entering pixel inspection.

![Visual Replay History mode at 200% spatial zoom with pan and pixel inspection controls](/assets/img/visual_recordings/spatial-zoom-pan.png)

## Pixel History and Shader Debug

1. **Pick a pixel:** Activate the pixel picker in the Frame Viewer and click any pixel in the rendered frame. The magnifier loupe samples in source-pixel space so coordinates stay exact at any zoom level.
2. **Inspect Pixel History:** The **Pixel History** pane lists every draw call that wrote to that `(x, y)` coordinate during the frame, along with the resulting colour and depth/stencil/blend outcome.
3. **Debug the shader:** Select a Pixel History entry to open **Shader Debug**, displaying the GLSL shader source side by side with per-invocation variables and registers for that pixel and draw call.

![Shader Debug panel showing GLSL shader source and per-invocation variables for a picked pixel](/assets/img/visual_recordings/shader-debugger.png)

## Manual extraction and headless player diagnostics

CodeTracer manages extraction and player startup automatically, but you can invoke the lower-level `ct` subcommands directly for headless or CI diagnostics:

```sh
ct trace extract-gfx -o /tmp/demo-gfx /tmp/demo-trace/trace.ct
ct gfx-replay --gfx-stream /tmp/demo-gfx --http --port 9000

# Force the software rendering backend for offscreen/CI environments:
ct gfx-replay --backend software --gfx-stream /tmp/demo-gfx --http --port 9000
```

## Current scope

Visual Replay focuses on native MCR `.ct` recordings with intercepted OpenGL/Vulkan activity. Programs that render through unsupported graphics APIs or bypass `--use-interpose` still produce regular native traces without the Frame Viewer, Pixel History, and Shader Debug panes.
