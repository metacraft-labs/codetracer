## tests/bench_rich_html_renderers.nim
##
## Head-to-head micro-benchmark comparing CodeTracer's shared Layer 1-3 backends:
##   1. ZGUI DOM Lowering (Layer 1 -> `zgui_view::Dom` commands + Stylo sheet)
##   2. GPUI Paint Lowering (Layer 1 -> Layer 2 `RichDisplayList` -> `GpuiPaintBatch`)
##   3. Offscreen RGBA Rasterizer (Layer 1 -> Layer 2 -> Layer 3 `RgbaImage` viewport)
##   4. Offscreen RGBA + Kitty PNG / Kitty RGBA / Unicode Octant emission
##
## Workloads:
##   A. Small Rich Event Log card (~20 lines HTML)
##   B. Custom HTML Debug Visualizer (tables + SVG sparkline + bar chart)
##   C. Full 500-line Markdown specification document
##   D. Full 400-line Org-mode milestones document

import std/[monotimes, strformat, strutils, times]
import ../src/common/rich_html

const RepoRoot = currentSourcePath().parentDir().parentDir()

proc build500LineMarkdown(): string =
  var lines: seq[string] = @[
    "# CodeTracer 500-Line Rich Renderer Benchmark Specification",
    "",
    "> [!NOTE]",
    "> Synthetic 500-line CommonMark/GFM benchmark exercising headings, prose, inline code, tables, lists, and syntax-highlighted code blocks.",
    "",
  ]
  for sec in 1 .. 18:
    lines.add fmt"## Section {sec}: Subsystem Pipeline & Telemetry"
    lines.add ""
    lines.add fmt"The **Layer 1-3 pipeline** processes section `{sec}` with *zero JavaScript* and shared `CodeTracer` design tokens (`#1b1b1b` canvas, `#22d3ee` cyan telemetry)."
    lines.add ""
    lines.add "| Metric | ZGUI | GPUI | TUI Kitty |"
    lines.add "|---|---|---|---|"
    lines.add fmt"| Parse + Sanitize | 0.08 ms | 0.08 ms | 0.08 ms |"
    lines.add fmt"| Layout / Lower | 0.22 ms | 0.34 ms | 0.34 ms |"
    lines.add fmt"| Raster / Emit | Stylo GPU | Metal/Vulkan | `f=100` PNG |"
    lines.add ""
    lines.add "```nim"
    lines.add fmt"proc benchStep{sec}*(nodes: seq[RichNode]): int ="
    lines.add "  # Shared Layer 2 display list lowering"
    lines.add "  let dl = layoutRichNodes(nodes, defaultLayoutOptions(760, rtkDark))"
    lines.add "  result = dl.ops.len"
    lines.add "```"
    lines.add ""
    lines.add fmt"- [x] Verified section {sec} invariant with zero allocations per glyph"
    lines.add fmt"- [ ] Stream live updates over Kitty `a=T,f=32` raw RGBA path"
    lines.add ""
  lines.join("\n")

proc build400LineOrg(): string =
  var lines: seq[string] = @[
    "#+TITLE: CodeTracer 400-Line Org-mode Benchmark",
    "#+AUTHOR: CodeTracer Benchmark Harness",
    "#+STATUS: Active",
    "",
  ]
  for m in 1 .. 20:
    let kw = if (m mod 3) == 0: "DONE" elif (m mod 3) == 1: "NEXT" else: "TODO"
    lines.add fmt"* {kw} [#A] Milestone M{m}: Shared Rich Renderer Stage :core:perf:"
    lines.add ":PROPERTIES:"
    lines.add fmt":ID: M{m}"
    lines.add ":BUDGET: < 3.0 ms"
    lines.add ":END:"
    lines.add fmt"Implements =stage_{m}= with *strict zero-JS* sanitization and /smooth/ TrueType AA."
    lines.add "- [X] Unit test coverage for =blessed_dom= and =doc_formats="
    lines.add "- [ ] Live Kitty split-pane scroll sync"
    lines.add "| Stage | Ops | Target |"
    lines.add "|-------+-----+--------|"
    lines.add fmt"| M{m}.1 | 128 | 1.2 ms |"
    lines.add fmt"| M{m}.2 | 256 | 2.1 ms |"
    lines.add "#+BEGIN_SRC rust"
    lines.add fmt"pub fn milestone_{m}(n: usize) -> usize {{ n * 2 + {m} }}"
    lines.add "#+END_SRC"
    lines.add ""
  lines.join("\n")

type
  BenchRow = object
    workload: string
    iters: int
    nodes: int
    drawOps: int
    parseMs: float64
    zguiMs: float64
    gpuiMs: float64
    rgbaViewMs: float64
    rgbaFullMs: float64
    kittyPngMs: float64
    kittyRgbaMs: float64
    octantMs: float64

proc runWorkload(name, html: string; iters: int; pack: FontPack): BenchRow =
  let opts = defaultLayoutOptions(760, rtkDark)
  let measurer = makeTtfMeasurer(pack)

  # Warmup glyph cache & JIT/branch predictors
  let warmNodes = parseRichHtml(html)
  let warmDl = layoutRichNodes(warmNodes, opts, measurer)
  discard rasterizeDisplayList(warmDl, pack, scrollY = 0, viewHeight = min(640, warmDl.height))

  result.workload = name
  result.iters = iters
  result.nodes = nodeCount(warmNodes)
  result.drawOps = warmDl.ops.len

  # 1. Layer 1 Parse + Sanitize
  var t0 = getMonoTime()
  for _ in 0 ..< iters:
    let n = parseRichHtml(html)
    doAssert n.len > 0
  result.parseMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(iters)

  # 2. ZGUI DOM Lowering (Layer 1 -> zgui_view::Dom command batch)
  t0 = getMonoTime()
  for _ in 0 ..< iters:
    let b = lowerToZguiCommands(warmNodes, rtkDark, includeStylesheet = false)
    doAssert b.commands.len > 0
  result.zguiMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(iters)

  # 3. GPUI Paint Lowering (Layer 2 Layout -> GpuiPaintBatch)
  t0 = getMonoTime()
  for _ in 0 ..< iters:
    let dl = layoutRichNodes(warmNodes, opts, measurer)
    let gp = lowerDisplayListToGpui(dl, scrollY = 0, viewHeight = 640)
    doAssert gp.totalPrimitives > 0
  result.gpuiMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(iters)

  # 4. Offscreen RGBA Raster (visible 760x640 viewport — what live TUI preview renders!)
  let viewIters = max(5, iters div 4)
  t0 = getMonoTime()
  for _ in 0 ..< viewIters:
    let dl = layoutRichNodes(warmNodes, opts, measurer)
    let img = rasterizeDisplayList(dl, pack, scrollY = 0, viewHeight = min(640, dl.height))
    doAssert img.width == 760
  result.rgbaViewMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(viewIters)

  # 5. Offscreen RGBA Full Page
  let fullIters = max(3, iters div 10)
  t0 = getMonoTime()
  for _ in 0 ..< fullIters:
    let img = rasterizeDisplayList(warmDl, pack, scrollY = 0, viewHeight = min(2400, warmDl.height))
    doAssert img.width == 760
  result.rgbaFullMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(fullIters)

  # 6. Terminal graphics emission (Kitty PNG vs Kitty RGBA vs Octant on 760x640 viewport)
  let viewImg = rasterizeDisplayList(warmDl, pack, scrollY = 0, viewHeight = min(640, warmDl.height))
  let emIters = max(5, iters div 5)
  t0 = getMonoTime()
  for _ in 0 ..< emIters:
    let e = emitRichImageToTui(viewImg, rgmKittyPng, 2, 42, 64, 32)
    doAssert e.emittedBytes > 0
  result.kittyPngMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(emIters)

  t0 = getMonoTime()
  for _ in 0 ..< emIters:
    let e = emitRichImageToTui(viewImg, rgmKittyRgba, 2, 42, 64, 32)
    doAssert e.emittedBytes > 0
  result.kittyRgbaMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(emIters)

  t0 = getMonoTime()
  for _ in 0 ..< emIters:
    let e = emitRichImageToTui(viewImg, rgmOctant, 2, 42, 64, 32)
    doAssert e.emittedBytes > 0
  result.octantMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0 / float64(emIters)

when isMainModule:
  let pack = loadDefaultFontPack(RepoRoot)
  echo "=== CodeTracer Shared Rich HTML Renderer Benchmark (Release, Warm Glyph Cache) ==="
  echo fmt"TrueType FontPack loaded: {pack.hasTrueType()} ({pack.loadedNames[frSansRegular]} / {pack.loadedNames[frMonoRegular]})"
  echo ""

  let md500Html = docToBlessedHtml(dfMarkdown, build500LineMarkdown())
  let org400Html = docToBlessedHtml(dfOrg, build400LineOrg())

  let rows = @[
    runWorkload("Event Log Card", SampleEventLogHtml, 100, pack),
    runWorkload("Custom SVG Visualizer", SampleCustomVisualizerHtml, 80, pack),
    runWorkload("500L Markdown Spec", md500Html, 30, pack),
    runWorkload("400L Org Milestones", org400Html, 30, pack),
  ]

  echo "| Workload | Nodes | DrawOps | L1 Parse | ZGUI DOM | GPUI Paint | RGBA 760x640 | Kitty PNG | Kitty RGBA | Octant |"
  echo "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
  for r in rows:
    echo fmt"| {r.workload} | {r.nodes} | {r.drawOps} | {r.parseMs:.3f} ms | {r.zguiMs:.3f} ms | {r.gpuiMs:.3f} ms | {r.rgbaViewMs:.2f} ms | {r.kittyPngMs:.2f} ms | {r.kittyRgbaMs:.2f} ms | {r.octantMs:.2f} ms |"
