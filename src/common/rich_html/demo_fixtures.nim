## rich_html/demo_fixtures.nim
##
## Built-in Blessed HTML fixtures exercising the full shared Rich HTML pipeline:
##   1. Custom Debug Visualizer (SVG latency sparkline + allocation bar chart + state table)
##   2. Rich Event Log HTML Stream (Agent Harbor & Chronology cards with `ct-bh-*` tones)
##   3. Sample Markdown, Org-mode, AsciiDoc, and reStructuredText documents
##
## Used by `markdown_tui.nim` (`Ctrl+V` / `--html-demo`), benchmarks, and visual QA.

const
  SampleCustomVisualizerHtml* = """
<article class="ct-doc">
  <h1>Custom Debug Visualizer: Frame Timing &amp; Heap Profile</h1>
  <p>Rendered via CodeTracer's shared <strong>Layer 1-3 Blessed HTML Renderer</strong> (zero JS, inline SVG charts + tabular telemetry).</p>

  <section class="ct-card" data-tone="info">
    <h3>Replay Latency Sparkline (ms / frame, last 16 ticks)</h3>
    <svg width="680" height="150" viewBox="0 0 680 150">
      <rect x="0" y="0" width="680" height="150" rx="6" fill="#141416" stroke="#323236" stroke-width="1" />
      <line x1="48" y1="25" x2="656" y2="25" stroke="#28282c" stroke-width="1" />
      <line x1="48" y1="65" x2="656" y2="65" stroke="#28282c" stroke-width="1" />
      <line x1="48" y1="105" x2="656" y2="105" stroke="#3a3a40" stroke-width="1" />
      <text x="40" y="29" fill="#81818a" font-size="10" text-anchor="end">20ms</text>
      <text x="40" y="69" fill="#81818a" font-size="10" text-anchor="end">10ms</text>
      <text x="40" y="109" fill="#81818a" font-size="10" text-anchor="end">0ms</text>
      <line x1="48" y1="45" x2="656" y2="45" stroke="#fb923c" stroke-width="1" />
      <text x="654" y="41" fill="#fb923c" font-size="10" text-anchor="end">SLA 15ms</text>
      <polygon points="56,105 56,92 96,86 136,89 176,78 216,82 256,74 296,68 336,34 376,62 416,75 456,81 496,79 536,85 576,88 616,84 648,87 648,105" fill="#173445" />
      <polyline points="56,92 96,86 136,89 176,78 216,82 256,74 296,68 336,34 376,62 416,75 456,81 496,79 536,85 576,88 616,84 648,87" fill="none" stroke="#22d3ee" stroke-width="2.4" />
      <circle cx="336" cy="34" r="4.5" fill="#f87171" stroke="#ffffff" stroke-width="1.5" />
      <text x="348" y="31" fill="#fca5a5" font-size="11" font-weight="bold">tick #482: 17.8ms (GC)</text>
      <text x="56" y="132" fill="#81818a" font-size="10">t=474</text>
      <text x="336" y="132" fill="#81818a" font-size="10" text-anchor="middle">t=482</text>
      <text x="648" y="132" fill="#81818a" font-size="10" text-anchor="end">t=490</text>
    </svg>
  </section>

  <section class="ct-card" data-tone="accent">
    <h3>Subsystem Memory Footprint (MiB)</h3>
    <svg width="680" height="120" viewBox="0 0 680 120">
      <rect x="0" y="0" width="680" height="120" rx="6" fill="#141416" stroke="#323236" stroke-width="1" />
      <text x="16" y="30" fill="#d4d4d8" font-size="11">Trace Index</text>
      <rect x="130" y="16" width="410" height="18" rx="4" fill="#22d3ee" />
      <text x="550" y="30" fill="#22d3ee" font-size="11" font-weight="bold">41.2 MiB</text>

      <text x="16" y="62" fill="#d4d4d8" font-size="11">Glyph Cache</text>
      <rect x="130" y="48" width="120" height="18" rx="4" fill="#a78bfa" />
      <text x="260" y="62" fill="#a78bfa" font-size="11" font-weight="bold">11.8 MiB</text>

      <text x="16" y="94" fill="#d4d4d8" font-size="11">RGBA Framebuf</text>
      <rect x="130" y="80" width="76" height="18" rx="4" fill="#4ade80" />
      <text x="216" y="94" fill="#4ade80" font-size="11" font-weight="bold">7.4 MiB</text>
    </svg>
  </section>

  <table class="ct-bh-table">
    <thead>
      <tr><th>Subsystem</th><th>State</th><th>p50</th><th>p99</th><th>Notes</th></tr>
    </thead>
    <tbody>
      <tr><td><code>blessed_dom</code></td><td><span class="ct-bh-badge" data-tone="success">HEALTHY</span></td><td>0.08 ms</td><td>0.21 ms</td><td>Zero-JS sanitizer</td></tr>
      <tr><td><code>layout_engine</code></td><td><span class="ct-bh-badge" data-tone="success">HEALTHY</span></td><td>0.19 ms</td><td>0.54 ms</td><td>Shared GPUI + TUI display list</td></tr>
      <tr><td><code>rgba_raster</code></td><td><span class="ct-bh-badge" data-tone="info">CACHED</span></td><td>1.42 ms</td><td>2.85 ms</td><td>Pure-Nim TTF analytic AA</td></tr>
      <tr><td><code>replay_worker</code></td><td><span class="ct-bh-badge" data-tone="warning">SPIKE</span></td><td>3.10 ms</td><td>17.8 ms</td><td>GC pause at tick #482</td></tr>
    </tbody>
  </table>
</article>
"""

  SampleEventLogHtml* = """
<article class="ct-doc">
  <h1>Rich Event Log &amp; Agent Harbor Stream</h1>
  <p>Chronology entries rendered with CodeTracer's backward-compatible <code>ct-bh-*</code> semantic tokens and <code>data-tone</code> badges.</p>

  <div class="ct-event-card" data-tone="success">
    <div class="ct-bh-row">
      <span class="ct-bh-badge" data-tone="success">CHECKPOINT</span>
      <strong>Build &amp; Mutation Gate Passed</strong>
      <span class="ct-bh-muted">tick #1042  +14.2ms</span>
    </div>
    <p>Verified <code>89</code> mutation control files and <code>94</code> DAP commands with zero drift across <strong>Nim</strong> and <strong>Rust</strong> lanes.</p>
  </div>

  <div class="ct-event-card" data-tone="warning">
    <div class="ct-bh-row">
      <span class="ct-bh-badge" data-tone="warning">SLA BREACH</span>
      <strong>RPC eth_call exceeded 15ms budget</strong>
      <span class="ct-bh-muted">tick #1089  17.8ms</span>
    </div>
    <div class="ct-org-drawer">
      <span class="ct-bh-key">service:</span> <span class="ct-bh-val">reth-node-01</span>
      <span class="ct-bh-key">trace_id:</span> <span class="ct-bh-val">0x9f4a..c21e</span>
      <span class="ct-bh-key">retry:</span> <span class="ct-bh-val">false</span>
    </div>
  </div>

  <div class="ct-event-card" data-tone="info">
    <div class="ct-bh-row">
      <span class="ct-bh-badge" data-tone="info">AGENT HARBOR</span>
      <strong>Visualizer Plugin Attached</strong>
      <span class="ct-bh-muted">tick #1104  0.9ms</span>
    </div>
    <p>Sanitized <code>42</code> Blessed HTML nodes from agent <code>perf-auditor</code>; stripped <code>0</code> unsafe tags; routed to <em>Kitty Graphics Protocol</em>.</p>
  </div>

  <div class="ct-event-card" data-tone="error">
    <div class="ct-bh-row">
      <span class="ct-bh-badge" data-tone="error">ASSERTION</span>
      <strong>Invariant Violation Caught in Sandbox</strong>
      <span class="ct-bh-muted">tick #1128  abort prevented</span>
    </div>
    <p>Blocked untrusted payload <code>&lt;script&gt;alert(1)&lt;/script&gt;</code> and <code>javascript:</code> URI before reaching Layer 2 layout.</p>
  </div>
</article>
"""

  SampleMarkdownDoc* = """
# CodeTracer Rich HTML & Fast TUI Preview

Welcome to **CodeTracer's shared 4-layer lightweight renderer** — serving *Markdown*, *Org-mode*, *AsciiDoc*, *reStructuredText*, Custom Debug Visualizers, and Rich Event Log cards from one **DRY** pipeline.

> [!TIP]
> Press `Ctrl+P` to toggle Live Graphical Preview right inside Kitty, Sixel, or Unicode Octant terminals. Press `Ctrl+V` to cycle Document, Custom SVG Visualizer, and Rich Event Log views!

## Architecture Layers

| Layer | Module | Output | Backends |
|---|---|---|---|
| Layer 1 | `blessed_dom` + `doc_formats` | Sanitized `RichNode` AST | Markdown, Org, AsciiDoc, RST, HTML |
| Layer 2 | `layout_engine` | `RichDisplayList` | Shared GPUI + Offscreen RGBA |
| Layer 3 | `rgba_raster` + `tui_graphics_bridge` | `RgbaImage` -> PTY bytes | Kitty, Sixel, Octant, GPUI, ZGUI |
| Layer 4 | `markdown_tui` (`ct-md-tui`) | `<30 ms` TUI editor | Split-pane live graphical preview |

## Highlighted Code Example

```nim
proc renderPreview*(doc: string; fmt: RichDocFormat): EmittedImage =
  # Layer 1 -> Layer 2 -> Layer 3 in under 3 milliseconds
  let html = docToBlessedHtml(fmt, doc)
  let (dl, img) = renderRichHtmlToImage(html, widthPx = 760, themeKind = rtkDark)
  emitRichImageToTui(img, rgmKittyPng, originRow = 2, originCol = 42, cols = 60, rows = 30)
```

## Milestone Checklist

- [x] Strict zero-JS Blessed HTML sanitizer (`blessed_dom.nim`)
- [x] Pure-Nim TrueType anti-aliased rasterizer (`SpaceGrotesk` + `SpaceMono`)
- [x] Pluggable `.md`, `.org`, `.adoc`, `.rst` document front-ends
- [ ] Interactive Vivafolio reactive data bindings (Phase 2)
"""

  SampleOrgDoc* = """
#+TITLE: CodeTracer Rich HTML & TUI Preview Milestones
#+AUTHOR: Zahary Karadjov
#+STATUS: Active Campaign

* DONE [#A] Layer 1: Shared Blessed HTML & Multi-Format Front-Ends :core:security:
:PROPERTIES:
:OWNER: rich-html-core
:BUDGET_MS: < 1.0 ms parse
:END:

Unified zero-JS sanitizer supporting =blessed_dom=, =markdown_doc=, and pluggable =doc_formats= for *.md*, *.org*, *.adoc*, and *.rst*.

- [X] Strip =<script>=, =on*= handlers, and =javascript:= URLs
- [X] Syntax-highlight =#+BEGIN_SRC= blocks across 12 languages
- [X] Render Org =TODO=/=DONE= badges, =[#A]= priorities, and =:tags:=

* NEXT [#A] Layer 2-3: Unified DisplayList & Pure-Nim TTF Rasterizer :graphics:tui:
#+BEGIN_SRC rust
// ZGUI Stylo DOM vs GPUI Quad Batch vs Offscreen RGBA
pub fn render_surface(nodes: &[RichNode]) -> DisplayList {
    layout_engine::compute(nodes, Theme::CodeTracerDark)
}
#+END_SRC

| Backend | Pipeline | Avg Frame (500L doc) | Status |
|---------+----------+----------------------+--------|
| ZGUI | Layer 1 -> Stylo DOM | 0.41 ms | Ready |
| GPUI | Layer 1-2 -> Quads/Text | 0.62 ms | Ready |
| TUI Kitty | Layer 1-3 -> RGBA/PNG | 2.15 ms | Live |

* TODO [#B] Phase 2: Vivafolio Block Protocol Integration :vivafolio:future:
- [ ] Bind bidirectional state JSON over DAP custom events
- [-] Add interactive hover tooltips on SVG data points
"""
