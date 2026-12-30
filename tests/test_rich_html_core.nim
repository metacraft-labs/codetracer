## tests/test_rich_html_core.nim
##
## Comprehensive unit & integration test suite for CodeTracer's shared 4-layer
## Rich HTML Renderer, Pluggable Markup Front-Ends (.md, .org, .adoc, .rst),
## Pure-Nim TrueType RGBA Rasterizer, Terminal Graphics Bridge, ZGUI/GPUI
## Adapters, and <30 ms TUI Document Editor.

import std/[monotimes, os, strutils, times, unittest]
import ../src/common/rich_html
import ../src/common/png
import ../src/common/terminal_graphics/emit
import ../src/frontend/tui/markdown_tui

const RepoRoot = currentSourcePath().parentDir().parentDir()

# The editor names no checkout, so its fonts are given the way a user gives them.
if not existsEnv("CODETRACER_FONT_DIR"):
  putEnv("CODETRACER_FONT_DIR", RepoRoot / "libs/codetracer-design-system")

suite "Layer 1 — Blessed HTML DOM & Zero-JS Security Sanitizer":
  test "strips script, style, iframe, on* handlers, and dangerous URIs":
    let dirty = """
      <div class="ct-card" onclick="alert(1)" data-tone="info">
        <h2>Safe Heading</h2>
        <script>window.pwned = true; alert("xss")</script>
        <style>body { display: none; }</style>
        <iframe src="https://evil.example"></iframe>
        <p style="color: #22d3ee; background: url(javascript:alert(1)); expression(1)">
          Click <a href="javascript:alert(2)">bad link</a> and
          <a href="https://codetracer.io">good link</a>.
          <img src="data:text/html;base64,PHNjcmlwdD4=" alt="bad" onerror="evil()" />
        </p>
      </div>
    """
    let clean = sanitizeRichHtml(dirty)
    check "<script" notin clean
    check "pwned" notin clean
    check "<style" notin clean
    check "<iframe" notin clean
    check "onclick" notin clean
    check "onerror" notin clean
    check "javascript:" notin clean
    check "url(" notin clean
    check "expression(" notin clean
    check "data:text/html" notin clean
    check "<h2>Safe Heading</h2>" in clean
    check "https://codetracer.io" in clean
    check "color: #22d3ee" in clean

  test "backward-compatible ct-bh-* classes, data-tone, and plain text extraction":
    let html = """<div class="ct-bh-row"><span class="ct-bh-badge" data-tone="success">OK</span><code>tick #42</code></div>"""
    let nodes = parseRichHtml(html)
    check nodes.len == 1
    check nodes[0].tag == "div"
    check "ct-bh-row" in nodes[0].classes
    let plain = richHtmlToPlainText(html)
    check "OK" in plain
    check "tick #42" in plain

  test "preserves safe inline SVG chart primitives while stripping SVG scripts":
    let svg = """<svg width="200" height="80" viewBox="0 0 200 80"><script>bad()</script><rect x="0" y="0" width="50" height="20" fill="#22d3ee" onload="x()"/><polyline points="0,10 50,20 100,5" stroke="#4ade80"/></svg>"""
    let clean = sanitizeRichHtml(svg)
    check "<svg" in clean
    check "<rect" in clean
    check "<polyline" in clean
    check "<script" notin clean
    check "onload" notin clean

suite "Layer 1 — Pluggable Rich Document Formats (.md, .org, .adoc, .rst)":
  test "extension detection covers all supported document formats":
    check detectDocFormat("README.md") == dfMarkdown
    check detectDocFormat("Pxor-Bugs.milestones.org") == dfOrg
    check detectDocFormat("guide.adoc") == dfAsciiDoc
    check detectDocFormat("spec.asciidoc") == dfAsciiDoc
    check detectDocFormat("index.rst") == dfRst
    check detectDocFormat("card.html") == dfHtml
    check isRichDocExtension("roadmap.org")
    check isRichDocExtension("manual.rst")
    check not isRichDocExtension("main.nim")

  test "Markdown GFM parsing, syntax highlighting, tables, callouts, and tasks":
    let hl = highlightDocLines(dfMarkdown, SampleMarkdownDoc)
    check hl.len > 15
    var foundHeading = false
    var foundCodeKw = false
    var foundTaskDone = false
    for ln in hl:
      for sp in ln.spans:
        if sp.kind == rskHeading1: foundHeading = true
        if sp.kind == rskCodeKw: foundCodeKw = true
        if sp.kind == rskCheckboxDone: foundTaskDone = true
    check foundHeading
    check foundCodeKw
    check foundTaskDone

    let html = docToBlessedHtml(dfMarkdown, SampleMarkdownDoc)
    check "<h1>" in html
    check "<table class=\"ct-bh-table\">" in html
    check "ct-callout" in html
    check "ct-tok-kw" in html
    check "DONE" in html

  test "Org-mode parsing & highlighting (TODO/DONE, priorities, tags, drawers, SRC, tables)":
    let hl = highlightDocLines(dfOrg, SampleOrgDoc)
    var sawDone, sawNext, sawPrio, sawTag, sawDrawer, sawCodeKw = false
    for ln in hl:
      for sp in ln.spans:
        case sp.kind
        of rskBadgeDone: sawDone = true
        of rskBadgeNext: sawNext = true
        of rskPriority: sawPrio = true
        of rskTag: sawTag = true
        of rskDrawer: sawDrawer = true
        of rskCodeKw: sawCodeKw = true
        else: discard
    check sawDone
    check sawNext
    check sawPrio
    check sawTag
    check sawDrawer
    check sawCodeKw

    let html = docToBlessedHtml(dfOrg, SampleOrgDoc)
    check "ct-doc-org" in html
    check "ct-org-drawer" in html
    check "ct-org-tag" in html
    check "data-tone=\"success\"" in html
    check "<table class=\"ct-bh-table\">" in html
    check "ct-tok-kw" in html
    check "<code>TODO</code>/<code>DONE</code>" in html
    check "/=DONE=" notin html

  test "parses real Metacraft .milestones.org file when available":
    let realOrg = "/tmp/codetracer-specs-rich-html/Pxor-Bugs.milestones.org"
    if fileExists(realOrg):
      let raw = readFile(realOrg)
      let slice = if raw.len > 16000: raw[0 ..< 16000] else: raw
      let hl = highlightDocLines(dfOrg, slice)
      let html = docToBlessedHtml(dfOrg, slice)
      let nodes = parseRichHtml(html)
      check hl.len > 50
      check nodes.len > 0
      check nodeCount(nodes) > 20

  test "AsciiDoc parsing & highlighting (headings, attrs, source blocks, admonitions, tables)":
    let adoc = """
= CodeTracer Architecture
:author: Metacraft Labs
:status: Verified

NOTE: All front-ends share Layer 1-2.

[source,nim]
----
proc hello*(x: int): int = x + 1
----

|===
| Layer | Role
| 1 | Sanitized DOM
| 2 | DisplayList
|===

* [x] Verified AsciiDoc support
* [ ] Future extension
"""
    let hl = highlightDocLines(dfAsciiDoc, adoc)
    check hl.len > 10
    let html = docToBlessedHtml(dfAsciiDoc, adoc)
    check "<h1>CodeTracer Architecture</h1>" in html
    check "ct-callout" in html
    check "ct-tok-kw" in html
    check "<table class=\"ct-bh-table\">" in html
    check "DONE" in html

  test "reStructuredText parsing & highlighting (underlines, code-block, note, simple table)":
    let rst = """
CodeTracer RST Guide
====================

Overview
--------

.. note::
   Zero-JS **blessed** output with ``inline_code`` and `Docs <https://codetracer.io>`_.

.. code-block:: python

   def trace_tick(n):
       return n * 2

======  ========
Tier    Protocol
======  ========
Tier 0  Kitty
Tier 4  Octant
======  ========
"""
    let hl = highlightDocLines(dfRst, rst)
    check hl.len > 10
    let html = docToBlessedHtml(dfRst, rst)
    check "<h1>CodeTracer RST Guide</h1>" in html
    check "<h2>Overview</h2>" in html
    check "ct-callout" in html
    check "ct-tok-kw" in html
    check "<table class=\"ct-bh-table\">" in html
    check "https://codetracer.io" in html

suite "Layer 2 & 3 — Layout Engine, TrueType RGBA Rasterizer & Backends":
  test "TrueType FontPack loads real TTF and renders non-empty anti-aliased PNG":
    let pack = loadDefaultFontPack(RepoRoot)
    check pack.hasTrueType()
    let html = docToBlessedHtml(dfMarkdown, SampleMarkdownDoc)
    let (dl, img) = renderRichHtmlToImage(html, widthPx = 760, themeKind = rtkDark, pack = pack)
    check dl.ops.len > 30
    check img.width == 760
    check img.height > 200
    # Verify non-uniform rendered pixels (text + cards + code block actually painted)
    var nonBgPixels = 0
    for i in 0 ..< img.width * img.height:
      let b = i * 4
      if img.pixels[b] != dl.bgColor.r or img.pixels[b + 1] != dl.bgColor.g or
         img.pixels[b + 2] != dl.bgColor.b:
        inc nonBgPixels
    check nonBgPixels > 10_000
    # Round-trip encode/decode PNG
    let encoded = encodePng(img.width, img.height, img.pixels)
    let decoded = decodePng(encoded)
    check decoded.width == img.width
    check decoded.height == img.height

  test "Custom HTML Visualizer with SVG chart lowers and rasterizes cleanly":
    let pack = loadDefaultFontPack(RepoRoot)
    let (dl, img) = renderRichHtmlToImage(SampleCustomVisualizerHtml, widthPx = 780,
                                          themeKind = rtkDark, pack = pack)
    var hasPoly, hasCircle, hasText = false
    for op in dl.ops:
      if op.kind == ropPolyline: hasPoly = true
      if op.kind == ropCircle: hasCircle = true
      if op.kind == ropText: hasText = true
    check hasPoly
    check hasCircle
    check hasText
    check img.height > 300

  test "Terminal graphics bridge emits Kitty PNG, Kitty RGBA, Sixel, Octant, and ASCII":
    let pack = loadDefaultFontPack(RepoRoot)
    let (_, img) = renderRichHtmlToImage(SampleEventLogHtml, widthPx = 420,
                                         maxHeightPx = 220, themeKind = rtkDark, pack = pack)
    let kittyPng = emitRichImageToTui(img, rgmKittyPng, 2, 40, 40, 14)
    check containsGraphicsEscape(kittyPng.bytes)
    check "a=T,f=100" in kittyPng.bytes
    check "C=1" in kittyPng.bytes

    let kittyRgba = emitRichImageToTui(img, rgmKittyRgba, 2, 40, 40, 14)
    check containsGraphicsEscape(kittyRgba.bytes)
    check "a=T,f=32,s=420,v=220" in kittyRgba.bytes

    let sixel = emitRichImageToTui(img, rgmSixel, 2, 40, 20, 8)
    check containsGraphicsEscape(sixel.bytes)
    check "\x1bPq" in sixel.bytes

    let octant = emitRichImageToTui(img, rgmOctant, 2, 40, 30, 10)
    check not containsGraphicsEscape(octant.bytes)
    check octant.emittedBytes > 100

    let ascii = emitRichImageToTui(img, rgmAscii, 2, 40, 30, 10)
    check not containsGraphicsEscape(ascii.bytes)
    check ascii.emittedBytes > 100

  test "ZGUI and GPUI adapters lower shared Layer 1-2 structures cleanly":
    let nodes = parseRichHtml(SampleCustomVisualizerHtml)
    let zguiBatch = lowerToZguiCommands(nodes, rtkDark)
    check zguiBatch.elementCount > 20
    check zguiBatch.textCount > 10
    var mappedVector = false
    for cmd in zguiBatch.commands:
      if cmd.kind == zckCreateElement and cmd.tagOrKey == "vector":
        mappedVector = true
    check mappedVector

    let dl = layoutRichNodes(nodes, defaultLayoutOptions(760, rtkDark))
    let gpuiBatch = lowerDisplayListToGpui(dl)
    check gpuiBatch.quads.len > 10
    check gpuiBatch.textRuns.len > 15
    check gpuiBatch.vectors.len > 5

suite "Layer 4 — Ultra-Fast TUI Editor & Live Preview":
  test "interactive editing, Ctrl+P preview toggle, Ctrl+V visualizer cycle, <30ms frame 0":
    let t0 = getMonoTime()
    var st = initMarkdownTui(initialContent = SampleMarkdownDoc,
                             graphicsMode = rgmOctant, previewOpen = false)
    let frame0 = st.renderEditorAndPreview()
    let frame0Ms = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0
    check frame0.len > 200
    check frame0Ms < 30.0

    # Type into line 0
    discard st.applyKey(TuiKey(kind: tkEnd))
    discard st.applyKey(TuiKey(kind: tkChar, ch: '!'))
    check st.dirty
    check st.lines[0].endsWith("!")

    # Toggle Ctrl+P live graphical preview ON
    discard st.applyKey(TuiKey(kind: tkCtrlP))
    check st.previewOpen
    let splitFrame = st.renderEditorAndPreview()
    check "│" in splitFrame

    # Cycle Ctrl+V to Custom HTML Visualizer, then Rich Event Log
    discard st.applyKey(TuiKey(kind: tkCtrlV))
    check st.previewSource == psCustomVisualizer
    discard st.applyKey(TuiKey(kind: tkCtrlV))
    check st.previewSource == psEventLog
    discard st.applyKey(TuiKey(kind: tkCtrlT))
    check st.themeKind == rtkLight

  test "unified SyntaxHighlightVM bridge preserves multi-line comments, docstrings, and quoted fences":
    # `initMarkdownTui` lazily installs the unified syntax highlighter bridge
    check not getRichCodeBlockHighlighter().isNil
    let md =
      "# Multi-line Code Blocks\n\n" &
      "```nim\n" &
      "#[\n" &
      "  multi-line Nim comment\n" &
      "]#\n" &
      "proc ok(): int = 42\n" &
      "```\n\n" &
      "```python\n" &
      "def f():\n" &
      "    \"\"\"line one\n" &
      "    line two docstring\"\"\"\n" &
      "    return 1\n" &
      "```\n\n" &
      "> ```rust\n" &
      "> /* multi-line\n" &
      ">    rust comment */\n" &
      "> fn main() {}\n" &
      "> ```\n"
    let html = docToBlessedHtml(dfMarkdown, md)
    check "<code class=\"language-nim\">" in html
    check "<code class=\"language-python\">" in html
    check "<code class=\"language-rust\">" in html
    check "<span class=\"ct-tok-cmt\">  multi-line Nim comment</span>" in html
    check "<span class=\"ct-tok-str\">    line two docstring" in html
    check "<blockquote><pre class=\"ct-code-block\"" in html
    check "<span class=\"ct-tok-cmt\">   rust comment */</span>" in html

    let hl = highlightDocLines(dfMarkdown, md)
    var sawNimCmt, sawPyDoc, sawRustCmt = false
    for ln in hl:
      for sp in ln.spans:
        if sp.kind == rskCodeCmt and "multi-line Nim comment" in sp.text:
          sawNimCmt = true
        if sp.kind == rskCodeStr and "line two docstring" in sp.text:
          sawPyDoc = true
        if sp.kind == rskCodeCmt and "rust comment */" in sp.text:
          sawRustCmt = true
    check sawNimCmt
    check sawPyDoc
    check sawRustCmt

  test "production Sixel strips, Retina ÷2 scaling, DEC ?2026 sync, SIGWINCH debounce, scrollbar, mouse wheel, and --preview-only":
    # 1. Retina HiDPI cell scaling: 14x34 -> Sixel 7x17, Kitty/iTerm2 preserve 14x34
    let (sW, sH, sDpi) = resolvePreviewCellPx(120, 40, 120 * 14, 40 * 34, rgmSixel)
    check sDpi == 2
    check sW == 7
    check sH == 17
    let (kW, kH, kDpi) = resolvePreviewCellPx(120, 40, 120 * 14, 40 * 34, rgmKittyPng)
    check kDpi == 2
    check kW == 14
    check kH == 34
    let (iW, iH, _) = resolvePreviewCellPx(120, 40, 120 * 14, 40 * 34, rgmITerm2)
    check iW == 14
    check iH == 34

    # 2. 60ms SIGWINCH debounce helper
    check not shouldFlushResize(false, 100.0)
    check not shouldFlushResize(true, 45.0)
    check shouldFlushResize(true, 60.0)

    # 3. SGR 1006 mouse wheel decoding
    check parseSgrMouseKey("64;20;10").kind == tkWheelUp
    check parseSgrMouseKey("65;20;10").kind == tkWheelDown
    check parseSgrMouseKey("0;20;10").kind == tkNone

    # 4. Full-pane --preview-only Sixel frame: DEC ?2026 sync, strip-chunked P9;0q,
    #    no tmux passthrough wrapper, scrollbar glyphs, and wheel scrolling
    var st = initMarkdownTui(initialContent = SampleMarkdownDoc,
                             graphicsMode = rgmSixel,
                             previewOnly = true,
                             syncOutput = true)
    st.termCols = 100
    st.termRows = 30
    st.termPixelW = 100 * 14
    st.termPixelH = 30 * 34
    let frame = st.renderEditorAndPreview()
    check frame.startsWith(SyncOutputBegin)
    check frame.endsWith(SyncOutputEnd)
    check "\x1bP9;0q\"1;1;" in frame
    check "\x1bPtmux;" notin frame
    check ("┃" in frame or "│" in frame)
    # Verify multiple horizontal strips emitted (28 body rows / 12 strip rows -> 3 strips)
    check frame.count("\x1bP9;0q\"1;1;") == 3
    for part in frame.split("\x1bP9;0q"):
      check part.len < 512 * 1024

    # Wheel down scrolls preview smoothly in preview-only mode
    let beforeScroll = st.previewScrollPx
    discard st.applyKey(TuiKey(kind: tkWheelDown))
    check st.previewScrollPx >= beforeScroll
    # Ctrl+F toggles split <-> preview-only
    discard st.applyKey(TuiKey(kind: tkCtrlF))
    check not st.previewOnly
    # Ctrl+G cycles graphics tier
    let oldMode = st.graphicsMode
    discard st.applyKey(TuiKey(kind: tkCtrlG))
    check st.graphicsMode != oldMode
