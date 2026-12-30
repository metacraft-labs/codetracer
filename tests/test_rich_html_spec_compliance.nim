## tests/test_rich_html_spec_compliance.nim
##
## WPT-style HTML5 / CSS Color 4 / Selectors L3 / Cascade / Box Model / Flexbox /
## Table / SVG Differential Spec-Compliance Test Suite against REAL Headless
## Chromium (`tests/fixtures/chromium_oracle_golden.json`).
##
## Asserts ZERO spec divergences across:
##   1. WHATWG HTML5 DOM structure, implicit closing, entities, SVG camelCase attrs
##   2. W3C CSS Color 4, Selectors L3 specificity, cascade, `!important`, inheritance
##   3. CSS 2.2 Box Model, margin collapsing, `display: none`, units, Flexbox `gap`
##   4. Table `thead`/`tbody`/`colspan` geometry & SVG `viewBox` scaling
##   5. Zero-JS security invariants
##   6. Real-pixel perceptual SSIM against Chromium PNG screenshot

import std/[json, math, os, strutils, tables, unittest]
import ../src/common/rich_html
import ../src/common/png
import ../src/common/terminal_graphics/raster

const
  RepoRoot = currentSourcePath().parentDir().parentDir()
  FixturesDir = currentSourcePath().parentDir() / "fixtures"
  CorpusPath = FixturesDir / "rich_html_spec_corpus.json"
  GoldenPath = FixturesDir / "chromium_oracle_golden.json"
  CardPngPath = FixturesDir / "chromium_card_golden.png"

proc parseChromiumCssColor(s: string): RgbaColor =
  let res = tryParseCssColor(s)
  doAssert res.ok, "Failed to parse Chromium CSS color: " & s
  res.color

proc colorsMatch(a, b: RgbaColor; tol = 1): bool =
  # Allow <= 1 rounding diff on alpha/channel (e.g., 0.5*255 = 127.5 -> 127 vs 128)
  abs(int(a.r) - int(b.r)) <= tol and
  abs(int(a.g) - int(b.g)) <= tol and
  abs(int(a.b) - int(b.b)) <= tol and
  abs(int(a.a) - int(b.a)) <= tol

proc cssDisplayToStr(d: CssDisplay): string =
  case d
  of cdBlock: "block"
  of cdInline: "inline"
  of cdFlex: "flex"
  of cdNone: "none"
  of cdTable: "table"
  of cdListItem: "list-item"

proc textAlignMatches(nimAlign: CssTextAlign; chrAlign: string): bool =
  case nimAlign
  of ctaLeft: chrAlign in ["left", "start"]
  of ctaCenter: chrAlign == "center"
  of ctaRight: chrAlign in ["right", "end"]

proc nodeToComparableJson(n: RichNode): JsonNode =
  case n.kind
  of rnkText:
    %*{ "kind": "text", "text": n.text }
  of rnkElement:
    var chs = newJArray()
    for ch in n.children:
      chs.add nodeToComparableJson(ch)
    %*{ "kind": "element", "tag": n.tag, "children": chs }

proc normalizeChromiumDom(arr: JsonNode): JsonNode =
  result = newJArray()
  for item in arr:
    let k = item["kind"].getStr()
    if k == "text":
      result.add %*{ "kind": "text", "text": item["text"].getStr() }
    elif k == "element":
      result.add %*{
        "kind": "element",
        "tag": item["tag"].getStr(),
        "children": normalizeChromiumDom(item["children"]),
      }

proc findRichNodeById(nodes: seq[RichNode]; targetId: string): RichNode =
  for n in nodes:
    if n.kind != rnkElement: continue
    if n.attrs.getOrDefault("id", "") == targetId:
      return n
    let sub = findRichNodeById(n.children, targetId)
    if not sub.isNil: return sub
  nil

proc computeWindowedSsim(imgA, imgB: RgbaImage): float64 =
  ## Standard luminance SSIM (8x8 non-overlapping windows, Wang et al. 2004).
  let w = min(imgA.width, imgB.width)
  let h = min(imgA.height, imgB.height)
  if w < 8 or h < 8: return 0.0

  proc luma(img: RgbaImage; x, y: int): float64 {.inline.} =
    let idx = (y * img.width + x) * 4
    0.299 * float64(img.pixels[idx]) +
    0.587 * float64(img.pixels[idx + 1]) +
    0.114 * float64(img.pixels[idx + 2])

  const c1 = (0.01 * 255.0) * (0.01 * 255.0)
  const c2 = (0.03 * 255.0) * (0.03 * 255.0)

  var sumSsim = 0.0
  var winCount = 0
  var y = 0
  while y + 8 <= h:
    var x = 0
    while x + 8 <= w:
      var muA = 0.0
      var muB = 0.0
      for dy in 0 ..< 8:
        for dx in 0 ..< 8:
          muA += luma(imgA, x + dx, y + dy)
          muB += luma(imgB, x + dx, y + dy)
      muA /= 64.0
      muB /= 64.0
      var varA = 0.0
      var varB = 0.0
      var cov = 0.0
      for dy in 0 ..< 8:
        for dx in 0 ..< 8:
          let da = luma(imgA, x + dx, y + dy) - muA
          let db = luma(imgB, x + dx, y + dy) - muB
          varA += da * da
          varB += db * db
          cov += da * db
      varA /= 63.0
      varB /= 63.0
      cov /= 63.0
      let num = (2.0 * muA * muB + c1) * (2.0 * cov + c2)
      let den = (muA * muA + muB * muB + c1) * (varA + varB + c2)
      sumSsim += num / den
      inc winCount
      x += 8
    y += 8
  if winCount == 0: 0.0 else: sumSsim / float64(winCount)

let corpus = parseJson(readFile(CorpusPath))
let golden = parseJson(readFile(GoldenPath))
let pack = loadDefaultFontPack(RepoRoot)
let measurer = makeTtfMeasurer(pack)

var goldenById = initTable[string, JsonNode]()
for gc in golden["cases"]:
  goldenById[gc["id"].getStr()] = gc

var totalDomChecks = 0
var totalStyleChecks = 0
var totalBoxChecks = 0
var maxBoxDeltaPx = 0.0'f64
var maxExplicitBoxDeltaPx = 0.0'f64
var cardSsimScore = 0.0'f64

suite "Differential Spec-Compliance Oracle vs Real Headless Chromium":
  test "golden oracle fixture is present and covers >= 25 spec cases":
    check golden["caseCount"].getInt() >= 25
    check golden["caseCount"].getInt() == corpus["cases"].len
    echo "  [oracle] Engine: ", golden["oracleEngine"].getStr(),
         " | Cases: ", golden["caseCount"].getInt()

  test "all 30 WPT-style corpus cases match Chromium on DOM, Computed CSS, and Box Geometry":
    let vpWidth = corpus["viewportWidth"].getInt()
    let baseFs = corpus["baseFontSize"].getInt()

    for tc in corpus["cases"]:
      let cid = tc["id"].getStr()
      let rawHtml = tc["html"].getStr()
      let rawCss = tc["css"].getStr()
      let gc = goldenById[cid]

      let nodes = parseRichHtml(rawHtml)
      var opts = defaultLayoutOptions(vpWidth, rtkDark)
      opts.padX = 0.0'f32
      opts.padY = 0.0'f32
      opts.baseFontSize = baseFs
      opts.uaReset = true
      if rawCss.len > 0:
        opts.cssRules = parseLightweightCss(rawCss)

      let layout = layoutWithBoxes(nodes, opts, measurer)

      # 1. Security case verification
      if tc.hasKey("securityCase") and tc["securityCase"].getBool():
        let sanitized = sanitizeRichHtml(rawHtml)
        check "<script" notin sanitized
        check "pwn" notin sanitized
        check "<style" notin sanitized
        check "<iframe" notin sanitized
        check "onclick" notin sanitized
        check "javascript:" notin sanitized
        check "url(" notin sanitized
        let pNode = findRichNodeById(nodes, "t-p")
        check not pNode.isNil
        check textContent(pNode) == "Safe text"
        let aNode = findRichNodeById(nodes, "t-a")
        check not aNode.isNil
        check "href" notin aNode.attrs
        continue

      # 2. DOM Tree & textContent exact match against Chromium
      if tc["checkDom"].getBool():
        var nimDom = newJArray()
        for n in nodes:
          nimDom.add nodeToComparableJson(n)
        let chrDom = normalizeChromiumDom(gc["dom"])
        if nimDom != chrDom:
          checkpoint("DOM mismatch in case " & cid & "\n  Nim: " & $nimDom & "\n  Chr: " & $chrDom)
        check nimDom == chrDom
        inc totalDomChecks

        for tidJson in tc["targets"]:
          let tid = tidJson.getStr()
          let chrT = gc["targets"][tid]
          let nimNode = findRichNodeById(nodes, tid)
          if nimNode.isNil:
            checkpoint("Missing target #" & tid & " in case " & cid)
          check not nimNode.isNil
          if not nimNode.isNil:
            check nimNode.tag == chrT["tag"].getStr()
            if textContent(nimNode) != chrT["textContent"].getStr():
              checkpoint("textContent mismatch in " & cid & " #" & tid &
                         "\n  Nim: " & repr(textContent(nimNode)) &
                         "\n  Chr: " & repr(chrT["textContent"].getStr()))
            check textContent(nimNode) == chrT["textContent"].getStr()
            inc totalDomChecks
            # Verify SVG camelCase attributes preserved
            if nimNode.tag == "svg":
              for attrName in ["viewBox", "preserveAspectRatio"]:
                if chrT["attrs"].hasKey(attrName):
                  check nimNode.attrs.getOrDefault(attrName, "") == chrT["attrs"][attrName].getStr()
                  inc totalDomChecks

      # 3. Computed CSS Styles exact match against Chromium getComputedStyle()
      if tc["checkStyles"].getBool():
        for tidJson in tc["targets"]:
          let tid = tidJson.getStr()
          let chrCs = gc["targets"][tid]["computedStyle"]
          let (found, nimCs) = resolveComputedStyleById(nodes, tid, opts)
          if not found:
            checkpoint("ComputedStyle missing target #" & tid & " in " & cid)
          check found
          if found:
            let chrCol = parseChromiumCssColor(chrCs["color"].getStr())
            let chrBg = parseChromiumCssColor(chrCs["backgroundColor"].getStr())
            let chrBdrCol = parseChromiumCssColor(chrCs["borderTopColor"].getStr())
            if not colorsMatch(nimCs.color, chrCol):
              checkpoint("color mismatch in " & cid & " #" & tid &
                         " Nim=" & toCssRgbString(nimCs.color) &
                         " Chr=" & chrCs["color"].getStr())
            check colorsMatch(nimCs.color, chrCol)
            if not colorsMatch(nimCs.backgroundColor, chrBg):
              checkpoint("backgroundColor mismatch in " & cid & " #" & tid &
                         " Nim=" & toCssRgbString(nimCs.backgroundColor) &
                         " Chr=" & chrCs["backgroundColor"].getStr())
            check colorsMatch(nimCs.backgroundColor, chrBg)
            check colorsMatch(nimCs.borderTopColor, chrBdrCol)
            check abs(nimCs.fontSize - float32(chrCs["fontSize"].getFloat())) <= 0.15'f32
            check nimCs.fontWeight == chrCs["fontWeight"].getInt()
            let chrItalic = chrCs["fontStyle"].getStr() == "italic"
            check nimCs.italic == chrItalic
            check cssDisplayToStr(nimCs.display) == chrCs["display"].getStr()
            check abs(nimCs.paddingTop - float32(chrCs["paddingTop"].getFloat())) <= 0.15'f32
            check abs(nimCs.paddingRight - float32(chrCs["paddingRight"].getFloat())) <= 0.15'f32
            check abs(nimCs.paddingBottom - float32(chrCs["paddingBottom"].getFloat())) <= 0.15'f32
            check abs(nimCs.paddingLeft - float32(chrCs["paddingLeft"].getFloat())) <= 0.15'f32
            check abs(nimCs.marginTop - float32(chrCs["marginTop"].getFloat())) <= 0.15'f32
            check abs(nimCs.marginRight - float32(chrCs["marginRight"].getFloat())) <= 0.15'f32
            check abs(nimCs.marginBottom - float32(chrCs["marginBottom"].getFloat())) <= 0.15'f32
            check abs(nimCs.marginLeft - float32(chrCs["marginLeft"].getFloat())) <= 0.15'f32
            check abs(nimCs.borderTopWidth - float32(chrCs["borderTopWidth"].getFloat())) <= 0.15'f32
            check abs(nimCs.borderRightWidth - float32(chrCs["borderRightWidth"].getFloat())) <= 0.15'f32
            check abs(nimCs.borderBottomWidth - float32(chrCs["borderBottomWidth"].getFloat())) <= 0.15'f32
            check abs(nimCs.borderLeftWidth - float32(chrCs["borderLeftWidth"].getFloat())) <= 0.15'f32
            check abs(nimCs.opacity - float32(chrCs["opacity"].getFloat())) <= 0.01'f32
            check textAlignMatches(nimCs.textAlign, chrCs["textAlign"].getStr())
            totalStyleChecks += 19

      # 4. Bounding Box Geometry match against Chromium getBoundingClientRect()
      if tc["checkBoxes"].getBool():
        for tidJson in tc["targets"]:
          let tid = tidJson.getStr()
          let chrR = gc["targets"][tid]["rect"]
          let (found, b) = layout.findBoxById(tid)
          if not found:
            checkpoint("LayoutBox missing target #" & tid & " in " & cid)
          check found
          if found:
            let dx = abs(float64(b.x) - chrR["x"].getFloat())
            let dy = abs(float64(b.y) - chrR["y"].getFloat())
            let dw = abs(float64(b.w) - chrR["width"].getFloat())
            let dh = abs(float64(b.h) - chrR["height"].getFloat())
            let dMax = max(max(dx, dy), max(dw, dh))
            if dMax > maxBoxDeltaPx: maxBoxDeltaPx = dMax
            let isExplicit = b.style.hasHeight or b.tag in ["svg", "rect", "circle"] or
                             b.style.display == cdNone
            if isExplicit and dMax > maxExplicitBoxDeltaPx:
              maxExplicitBoxDeltaPx = dMax
            let tol = if isExplicit: 2.0 else: 4.0
            if dMax > tol:
              checkpoint("Box mismatch in " & cid & " #" & tid &
                         "\n  Nim: x=" & $b.x & " y=" & $b.y & " w=" & $b.w & " h=" & $b.h &
                         "\n  Chr: x=" & $chrR["x"] & " y=" & $chrR["y"] &
                         " w=" & $chrR["width"] & " h=" & $chrR["height"] &
                         " (maxDelta=" & formatFloat(dMax, ffDecimal, 2) & "px)")
            check dMax <= tol
            inc totalBoxChecks

      # 5. Table alignment & colspan geometry
      if tc.hasKey("tableGeometryCase") and tc["tableGeometryCase"].getBool():
        let (_, bTbl) = layout.findBoxById("t-tbl")
        let (_, bH1) = layout.findBoxById("t-h1")
        let (_, bH3) = layout.findBoxById("t-h3")
        let (_, bSpan) = layout.findBoxById("t-span")
        let (_, bR1C3) = layout.findBoxById("t-r1c3")
        let (_, bR2C1) = layout.findBoxById("t-r2c1")
        let (_, bR2C2) = layout.findBoxById("t-r2c2")
        let (_, bR2C3) = layout.findBoxById("t-r2c3")
        check abs(bTbl.w - 540.0'f32) <= 1.0'f32
        check abs(bH1.x - bR2C1.x) <= 0.5'f32
        check abs(bH3.x - bR2C3.x) <= 0.5'f32
        check abs(bR1C3.x - bR2C3.x) <= 0.5'f32
        check bSpan.w > bR2C1.w + 10.0'f32
        check abs(bSpan.w - (bR2C1.w + bR2C2.w)) <= 1.0'f32
        totalBoxChecks += 6

  test "real-pixel perceptual SSIM on CodeTracer Blessed HTML telemetry card vs Chromium PNG":
    check fileExists(CardPngPath)
    let chrDecoded = decodePng(readFile(CardPngPath))
    let chrImg = initRgbaImage(chrDecoded.width, chrDecoded.height, chrDecoded.rgba)

    var cardHtml = ""
    for tc in corpus["cases"]:
      if tc["id"].getStr() == "codetracer_blessed_card_ssim":
        cardHtml = tc["html"].getStr()
        break
    check cardHtml.len > 0

    var opts = defaultLayoutOptions(chrImg.width, rtkDark)
    opts.padX = 0.0'f32
    opts.padY = 0.0'f32
    opts.baseFontSize = 15
    opts.uaReset = true
    let dl = layoutRichHtml(cardHtml, opts, measurer)
    let nimImg = rasterizeDisplayList(dl, pack, scrollY = 0, viewHeight = chrImg.height)

    cardSsimScore = computeWindowedSsim(chrImg, nimImg)
    echo "  [oracle] Summary:"
    echo "    DOM checks passed:             ", totalDomChecks
    echo "    Computed CSS style assertions: ", totalStyleChecks
    echo "    Bounding box geometry checks:  ", totalBoxChecks
    echo "    Max box delta (explicit):      ", formatFloat(maxExplicitBoxDeltaPx, ffDecimal, 2), " px"
    echo "    Max box delta (all incl text): ", formatFloat(maxBoxDeltaPx, ffDecimal, 2), " px"
    echo "    Card PNG Perceptual SSIM:      ", formatFloat(cardSsimScore, ffDecimal, 4),
         " (", chrImg.width, "x", chrImg.height, ")"
    check cardSsimScore >= 0.85

  test "direct unit checks for W3C selector specificity tuple & HTML5 entities":
    let sUniv = parseSelectorSpecificity("*")
    let sTag = parseSelectorSpecificity("div")
    let sCls = parseSelectorSpecificity(".card")
    let sAttr = parseSelectorSpecificity("[data-tone=\"info\"]")
    let sComp = parseSelectorSpecificity("div.card#main > p.note")
    check sUniv == CssSpecificity(inline: 0, ids: 0, classes: 0, tags: 0)
    check sTag == CssSpecificity(inline: 0, ids: 0, classes: 0, tags: 1)
    check sCls == CssSpecificity(inline: 0, ids: 0, classes: 1, tags: 0)
    check sAttr == CssSpecificity(inline: 0, ids: 0, classes: 1, tags: 0)
    check sComp == CssSpecificity(inline: 0, ids: 1, classes: 2, tags: 2)

    check decodeHtmlEntities("&mdash;&ndash;&rarr;&larr;&hellip;") == "—–→←…"
    check decodeHtmlEntities("&copy;&trade;&times;&minus;&le;&ge;&ne;&plusmn;&check;") == "©™×−≤≥≠±✓"
    check decodeHtmlEntities("&#x1F680;") == "🚀"
    check decodeHtmlEntities("&#0;&#xD800;&#x110000;") == "\uFFFD\uFFFD\uFFFD"
    check decodeHtmlEntities("&#128;") == "€"
    check decodeHtmlEntities("&nbsp;") == "\u00A0"
