// The desktop binding's surface read over an editor that draws a flow: one
// read measures each element once, however many lines, glyphs, column markers
// and flow values the editor has.
//
// The read used to measure the same elements again for every line: each
// line's extras looked through every glyph and column marker of the editor,
// and each gutter row looked for its view line among all of them. On the
// Pascal sudoku solver's `main`, with its flow drawn, one read took up to
// 2.7 s, and 571 reads spent 9.8 s in `getBoundingClientRect` alone
// (codetracer-pm issue 2026-11-26-pascal-sudoku-flow-of-main-makes-the-
// renderer-unresponsive-on-both-renderers). `readSurface` now measures each
// element once per read (`measure`, `styleOf`, `query`): the read writes
// nothing, so an element's box and style cannot change within it.
//
// The page here is an editor's DOM as the desktop draws it (gutter rows, view
// lines, glyph widgets, column breakpoint markers and flow value chips), in a
// real Chromium, read by the binding's own `readSurface`. The cost is counted,
// not timed: the page's own `getBoundingClientRect` counts its calls.
//
// Run: node src/tests/scenarios/bindings/playwright/editor-surface-reader.test.ts
// (inside the dev shell, which links node_modules/playwright).

import { createRequire } from "node:module";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { readSurface, readSurfaceInPage, surfaceExpression } from "./codetracer-binding.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, "../../../../..");
const require = createRequire(import.meta.url);
const { chromium } = require(path.join(REPO, "node_modules/playwright"));

const LINES = 60;
const LINE_PX = 19;
const VALUES_PER_LINE = 4;

let failures = 0;
const check = (ok: boolean, what: string) => {
  console.log(`  ${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures++;
};

const page_html = `<!doctype html><html><body style="margin:0">
<div id="editorComponent-0" data-file-name="sudoku.pas" style="position:relative;width:1200px;height:${LINES * LINE_PX + 40}px">
 <div class="monaco-editor" style="position:relative;width:100%;height:100%">
  <div class="margin" style="position:absolute;left:0;width:60px;height:100%">
   <div class="glyph-margin" style="position:absolute;left:0;width:18px;height:100%"></div>
   <div class="margin-view-overlays" id="gutters"></div>
   <div class="glyph-margin-widgets" id="glyphs"></div>
  </div>
  <div class="monaco-scrollable-element editor-scrollable" style="position:absolute;left:60px;right:0;height:100%">
   <div class="view-overlays" id="overlays"></div>
   <div class="view-lines" id="lines"></div>
   <div class="contentWidgets" id="widgets"></div>
  </div>
 </div>
</div>
<script>
  const g = document.getElementById("gutters"), l = document.getElementById("lines");
  const gl = document.getElementById("glyphs"), ov = document.getElementById("overlays");
  const w = document.getElementById("widgets");
  for (let i = 1; i <= ${LINES}; i++) {
    const top = (i - 1) * ${LINE_PX};
    const gr = document.createElement("div");
    gr.className = "gutter"; gr.setAttribute("data-line", String(i));
    gr.style.cssText = "position:absolute;top:" + top + "px;height:${LINE_PX}px;width:40px;left:18px";
    gr.innerHTML = '<span class="gutter-line">' + i + '</span>';
    g.appendChild(gr);
    const vl = document.createElement("div");
    vl.className = "view-line";
    vl.style.cssText = "position:absolute;top:" + top + "px;height:${LINE_PX}px;left:0";
    vl.innerHTML = '<span>  board[' + i + '] := solve(board, ' + i + ');</span>';
    l.appendChild(vl);
    const glyph = document.createElement("div");
    glyph.className = "cgmr gutter-glyph-hint";
    glyph.style.cssText = "position:absolute;top:" + top + "px;height:${LINE_PX}px;width:16px";
    gl.appendChild(glyph);
    const mark = document.createElement("span");
    mark.className = "ct-column-breakpoint-marker";
    mark.style.cssText = "position:absolute;top:" + top + "px;left:" + (8 * (i % 20)) + "px;height:${LINE_PX}px;width:4px";
    l.appendChild(mark);
    const fr = document.createElement("div");
    fr.className = "flow-taken";
    fr.style.cssText = "position:absolute;top:" + top + "px;height:${LINE_PX}px;width:100%";
    ov.appendChild(fr);
    const wd = document.createElement("div");
    wd.setAttribute("widgetid", "ct-flow-" + i);
    wd.style.cssText = "position:absolute;top:" + top + "px;left:400px;height:${LINE_PX}px";
    let pills = "";
    for (let k = 0; k < ${VALUES_PER_LINE}; k++) {
      pills += '<span class="ct-omni-value"><span class="ct-omni-name">v' + k + '</span>' +
        '<span id="flow-line-value-box-' + i + '-' + k + '-v' + k + '" class="flow-line-value-box" style="display:inline-block;max-width:120px">' + (i * k) + '</span></span>';
    }
    wd.innerHTML = pills;
    w.appendChild(wd);
  }
  // Count every real measurement the read makes.
  const real = Element.prototype.getBoundingClientRect;
  window.__rects = 0;
  Element.prototype.getBoundingClientRect = function () { window.__rects++; return real.call(this); };
</script></body></html>`;

const browser = await chromium.launch({
  executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH || undefined,
});
try {
  const page = await browser.newPage({ viewport: { width: 1300, height: LINES * LINE_PX + 100 } });
  await page.setContent(page_html);
  const read = async (memo: boolean) => await page.evaluate(
    `(() => { window.__rects = 0;
       const root = (${readSurface.toString()})(${memo});
       const ed = root.children.find((c) => c.role === "editor");
       const lines = (ed?.children ?? []).filter((c) => c.role === "line");
       const values = (ed?.children ?? []).filter((c) => c.role === "flow-value");
       return { rects: window.__rects, all: document.getElementsByTagName("*").length, lines: lines.length, values: values.length,
                glyph: lines[0]?.props.glyph, cols: lines[2]?.props["inline-breakpoints"],
                tree: JSON.stringify(root) };
     })()`) as { rects: number; all: number; lines: number; values: number; glyph: string;
                 cols: string[]; tree: string };

  const plain = await read(false);
  const memo = await read(true);
  console.log(`editor surface over ${LINES} lines, ${LINES * VALUES_PER_LINE} flow values: ` +
              `${plain.rects} measurements unmemoized, ${memo.rects} memoized`);
  check(memo.lines === LINES, `every line is read (${memo.lines})`);
  check(memo.glyph === "hint", `a line's glyph is read (${memo.glyph})`);
  check((memo.cols ?? []).length === 1, `a line's column breakpoint is read (${JSON.stringify(memo.cols)})`);
  check(memo.tree === plain.tree, "the memoized read gives the same tree as the plain one");
  check(memo.rects <= memo.all, `each element is measured at most once (${memo.rects} <= ${memo.all} elements)`);
  // The control: the same read without the memo measures the same elements
  // many times over, so the bound above is not one any read meets.
  check(plain.rects > 3 * memo.all, `without the memo the read measures far more (${plain.rects} > 3 x ${memo.all})`);

  // The binding's whole read (`surfaceExpression`: readSurface and every
  // extension) comes back as one string, and that string is the tree the
  // same read returns as an object.
  const expr = surfaceExpression();
  const asObject = expr.replace(/return JSON\.stringify\(root\); \}\)\(\)$/, "return root; })()");
  check(asObject !== expr, "the object form of the read is derived from the binding's own");
  const text = await page.evaluate(expr);
  const tree = await page.evaluate(asObject);
  check(typeof text === "string", `the read returns one string (${typeof text})`);
  check(typeof text === "string" && JSON.stringify(JSON.parse(text)) === JSON.stringify(tree),
        "the string is the tree the object read returns");

  // The binding installs its reader once and then only calls it: after the
  // first read, a read sends a few dozen bytes, not the reader's source.
  const sent: number[] = [];
  const counting = { evaluate: (e: string) => { sent.push(e.length); return page.evaluate(e); } };
  const first = await readSurfaceInPage(counting);
  const firstSent = sent.reduce((a, b) => a + b, 0);
  sent.length = 0;
  const second = await readSurfaceInPage(counting);
  check(firstSent > 10000, `the first read installs the reader (${firstSent} bytes sent)`);
  check(sent.length === 1 && sent[0] < 200, `a later read sends only the call (${JSON.stringify(sent)} bytes)`);
  check(JSON.stringify(first) === JSON.stringify(second) && JSON.stringify(second) === JSON.stringify(JSON.parse(text as string)),
        "the installed reader reads the same tree");
  // A page that navigates has lost the reader, and gets it again.
  await page.goto("data:text/html," + encodeURIComponent(page_html));
  sent.length = 0;
  const again = await readSurfaceInPage(counting);
  check(sent.length === 3 && (again.children ?? []).some((c: any) => c.role === "editor"),
        `after a navigation the reader is installed again (${sent.length} evaluations)`);
} finally {
  await browser.close();
}

if (failures > 0) {
  console.log(`FAIL: editor-surface-reader: ${failures} check(s)`);
  process.exit(1);
}
console.log("PASS: editor-surface-reader");
