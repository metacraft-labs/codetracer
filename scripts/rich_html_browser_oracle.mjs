#!/usr/bin/env node
/**
 * scripts/rich_html_browser_oracle.mjs
 *
 * Differential Browser Spec-Compliance Oracle for CodeTracer's Rich HTML Renderer.
 * Drives REAL Headless Chromium (via Playwright) with the exact same SpaceGrotesk
 * and SpaceMono TrueType fonts used by `src/common/rich_html/truetype_raster.nim`.
 *
 * Reads:  tests/fixtures/rich_html_spec_corpus.json
 * Writes: tests/fixtures/chromium_oracle_golden.json
 *         tests/fixtures/chromium_card_golden.png (for real-pixel SSIM comparison)
 *
 * NOT-A-CI-GATE: a golden generator, not a check -- run by hand when the corpus
 * changes; tests/test_rich_html_spec_compliance.nim is the gate that reads its
 * output.
 */

import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");

function findPlaywrightModule() {
  const candidates = [
    process.env.PLAYWRIGHT_MODULE,
    path.join(repoRoot, "node_modules/playwright/index.mjs"),
    path.join(repoRoot, "node_modules/playwright-core/index.mjs"),
    "/tmp/isonim-decider-review/node_modules/playwright/index.mjs",
  ].filter(Boolean);
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error(
    "Could not locate Playwright module. Set PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs"
  );
}

function findChromiumExecutable() {
  if (process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE &&
      fs.existsSync(process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE)) {
    return process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;
  }
  const direct = [
    "/nix/store/2rbs3n8vrrlw6h99psmxrr3jabfx0bdc-playwright-chromium-headless-shell/chrome-linux/headless_shell",
    "/nix/store/8cmbqjr9h38wbrniixqpgqmi9sl4xvdn-playwright-chromium/chrome-linux/chrome",
  ];
  for (const c of direct) {
    if (fs.existsSync(c)) return c;
  }
  if (fs.existsSync("/nix/store")) {
    for (const entry of fs.readdirSync("/nix/store")) {
      if (entry.includes("playwright-chromium-headless-shell") && !entry.endsWith(".drv")) {
        const p1 = path.join("/nix/store", entry, "chrome-linux/headless_shell");
        const p2 = path.join("/nix/store", entry, "chrome-headless-shell-linux64/chrome-headless-shell");
        if (fs.existsSync(p1)) return p1;
        if (fs.existsSync(p2)) return p2;
      }
    }
    for (const entry of fs.readdirSync("/nix/store")) {
      if (entry.includes("playwright-chromium") && !entry.endsWith(".drv")) {
        const p1 = path.join("/nix/store", entry, "chrome-linux/chrome");
        if (fs.existsSync(p1)) return p1;
      }
    }
  }
  return undefined; // Let Playwright resolve its default binary
}

function buildFontFaceCss() {
  const roots = [
    process.env.CODETRACER_FONT_DIR,
    path.join(repoRoot, "libs/codetracer-design-system"),
    "/home/zahary/m/dev/codetracer/libs/codetracer-design-system",
  ].filter(Boolean);

  function loadFontB64(relPaths) {
    for (const r of roots) {
      for (const rel of relPaths) {
        const full = path.join(r, rel);
        if (fs.existsSync(full)) {
          return { path: full, b64: fs.readFileSync(full).toString("base64") };
        }
      }
    }
    return null;
  }

  const faces = [
    {
      family: "Space Grotesk",
      weight: "400",
      style: "normal",
      file: loadFontB64([
        "SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Regular.ttf",
        "SpaceGrotesk-Regular.ttf",
      ]),
    },
    {
      family: "Space Grotesk",
      weight: "700",
      style: "normal",
      file: loadFontB64([
        "SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Bold.ttf",
        "SpaceGrotesk-Bold.ttf",
      ]),
    },
    {
      family: "Space Mono",
      weight: "400",
      style: "normal",
      file: loadFontB64([
        "SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-Regular.ttf",
        "SpaceMono-Regular.ttf",
      ]),
    },
    {
      family: "Space Mono",
      weight: "700",
      style: "normal",
      file: loadFontB64([
        "SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-Bold.ttf",
        "SpaceMono-Bold.ttf",
      ]),
    },
  ];

  let css = "";
  const loadedFonts = [];
  for (const f of faces) {
    if (!f.file) continue;
    loadedFonts.push(`${f.family} ${f.weight}: ${path.basename(f.file.path)}`);
    css += `@font-face { font-family: '${f.family}'; font-weight: ${f.weight}; font-style: ${f.style}; src: url(data:font/ttf;base64,${f.file.b64}) format('truetype'); }\n`;
  }
  return { css, loadedFonts };
}

async function main() {
  const corpusPath = path.join(repoRoot, "tests/fixtures/rich_html_spec_corpus.json");
  const outGoldenPath = path.join(repoRoot, "tests/fixtures/chromium_oracle_golden.json");
  const outCardPngPath = path.join(repoRoot, "tests/fixtures/chromium_card_golden.png");

  const corpus = JSON.parse(fs.readFileSync(corpusPath, "utf8"));
  const pwModPath = findPlaywrightModule();
  const { chromium } = await import(pathToFileURL(pwModPath).href);
  const executablePath = findChromiumExecutable();
  const { css: fontFaceCss, loadedFonts } = buildFontFaceCss();

  console.log(`[oracle] Chromium binary: ${executablePath ?? "(playwright default)"}`);
  console.log(`[oracle] Loaded TrueType fonts: ${loadedFonts.join(", ")}`);

  const browser = await chromium.launch({
    headless: true,
    executablePath,
    args: ["--font-render-hinting=none", "--disable-lcd-text"],
  });

  const browserVersion = browser.version();
  const context = await browser.newContext({
    viewport: { width: corpus.viewportWidth, height: 1200 },
    deviceScaleFactor: 1,
  });
  const page = await context.newPage();

  const results = [];
  for (const tc of corpus.cases) {
    const htmlDoc = `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
${fontFaceCss}
${corpus.resetCss}
${tc.css || ""}
</style>
</head>
<body><div id="oracle-root" style="margin: 0; padding: 0;">${tc.html}</div></body>
</html>`;

    await page.setContent(htmlDoc, { waitUntil: "load" });
    await page.evaluate(() => document.fonts.ready);

    const extracted = await page.evaluate((targetIds) => {
      function serializeDom(node) {
        if (node.nodeType === Node.TEXT_NODE) {
          return { kind: "text", text: node.nodeValue };
        }
        if (node.nodeType === Node.ELEMENT_NODE) {
          const attrs = {};
          for (const a of node.attributes) {
            attrs[a.name] = a.value;
          }
          const children = [];
          for (const ch of node.childNodes) {
            const s = serializeDom(ch);
            if (s) children.push(s);
          }
          return {
            kind: "element",
            tag: node.tagName.toLowerCase(),
            attrs,
            children,
          };
        }
        return null;
      }

      const rootEl = document.getElementById("oracle-root");
      const rootChildren = [];
      for (const ch of rootEl.childNodes) {
        const s = serializeDom(ch);
        if (s) rootChildren.push(s);
      }

      const targets = {};
      for (const id of targetIds) {
        const el = document.getElementById(id);
        if (!el) {
          targets[id] = { found: false };
          continue;
        }
        const cs = getComputedStyle(el);
        const r = el.getBoundingClientRect();
        const attrs = {};
        for (const a of el.attributes) {
          attrs[a.name] = a.value;
        }
        targets[id] = {
          found: true,
          tag: el.tagName.toLowerCase(),
          textContent: el.textContent,
          attrs,
          computedStyle: {
            color: cs.color,
            backgroundColor: cs.backgroundColor,
            fontSize: parseFloat(cs.fontSize),
            fontWeight: parseInt(cs.fontWeight, 10) || 400,
            fontStyle: cs.fontStyle,
            display: cs.display,
            paddingTop: parseFloat(cs.paddingTop),
            paddingRight: parseFloat(cs.paddingRight),
            paddingBottom: parseFloat(cs.paddingBottom),
            paddingLeft: parseFloat(cs.paddingLeft),
            marginTop: parseFloat(cs.marginTop),
            marginRight: parseFloat(cs.marginRight),
            marginBottom: parseFloat(cs.marginBottom),
            marginLeft: parseFloat(cs.marginLeft),
            borderTopWidth: parseFloat(cs.borderTopWidth),
            borderRightWidth: parseFloat(cs.borderRightWidth),
            borderBottomWidth: parseFloat(cs.borderBottomWidth),
            borderLeftWidth: parseFloat(cs.borderLeftWidth),
            borderTopColor: cs.borderTopColor,
            opacity: parseFloat(cs.opacity),
            textAlign: cs.textAlign,
          },
          rect: {
            x: Math.round(r.x * 100) / 100,
            y: Math.round(r.y * 100) / 100,
            width: Math.round(r.width * 100) / 100,
            height: Math.round(r.height * 100) / 100,
          },
        };
      }
      return { dom: rootChildren, targets };
    }, tc.targets);

    let screenshotInfo = null;
    if (tc.captureScreenshot) {
      const cardRect = extracted.targets["t-card"]?.rect;
      const clipW = corpus.viewportWidth;
      const clipH = Math.ceil((cardRect ? cardRect.y + cardRect.height : 220));
      await page.screenshot({
        path: outCardPngPath,
        clip: { x: 0, y: 0, width: clipW, height: clipH },
      });
      screenshotInfo = {
        path: "tests/fixtures/chromium_card_golden.png",
        width: clipW,
        height: clipH,
      };
    }

    results.push({
      id: tc.id,
      category: tc.category,
      dom: extracted.dom,
      targets: extracted.targets,
      screenshot: screenshotInfo,
    });
  }

  await browser.close();

  const golden = {
    schemaVersion: 1,
    oracleEngine: `Chromium ${browserVersion}`,
    viewportWidth: corpus.viewportWidth,
    baseFontSize: corpus.baseFontSize,
    loadedFonts,
    caseCount: results.length,
    cases: results,
  };

  fs.writeFileSync(outGoldenPath, JSON.stringify(golden, null, 2) + "\n", "utf8");
  console.log(`[oracle] Wrote ${results.length} Chromium golden cases -> ${outGoldenPath}`);
  console.log(`[oracle] Wrote Chromium card PNG -> ${outCardPngPath}`);
}

main().catch((err) => {
  console.error("[oracle] FATAL:", err);
  process.exit(1);
});
