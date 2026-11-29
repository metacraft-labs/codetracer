// The desktop binding reads a variable or a call only where its pane shows
// it. A row scrolled out of the State or Call Trace pane still has a box and
// is not hidden, so a reader that judged rows by that alone read what a user
// cannot see: on a 600 px window the tour's `value-of("left", "6")` held with
// `left` six rows below the State pane's last drawn row (codetracer-pm issue
// 2026-11-29-tour-step-7-1-passes-or-fails-by-where-the-vscode-split-layout-
// puts-the-event-log). The pages here are each pane's DOM as the front-end
// renders it, overflowing a short pane, read by the binding's own
// `readSurface` in a real Chromium.
//
// Run: node src/tests/scenarios/bindings/playwright/clipped-rows.test.ts
// (inside the dev shell, which links node_modules/playwright).

import { createRequire } from "node:module";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { readSurface } from "./codetracer-binding.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, "../../../../..");
const require = createRequire(import.meta.url);
const { chromium } = require(path.join(REPO, "node_modules/playwright"));

const NAMES = ["EXPRESSIONS", "OPERATIONS", "__cached__", "__doc__", "__file__", "__loader__", "__name__",
  "__package__", "__spec__", "add", "apply_op", "div", "evaluate", "left", "main", "mul", "right", "sub"];
const ROW_PX = 20;
const PANE_PX = 120; // six rows

let failures = 0;
const check = (ok: boolean, what: string) => {
  console.log(`  ${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures++;
};

const page_html = `<!doctype html><html><body style="margin:0">
<div id="stateComponent-0" style="position:absolute;left:0;top:0;width:500px">
  <div class="state-scroll" style="height:${PANE_PX}px;overflow:auto">
    ${NAMES.map((n) => `<div data-variable-name="${n}" style="height:${ROW_PX}px"><span class="value">${n === "left" ? "6" : "x"}</span></div>`).join("")}
  </div>
</div>
<div id="calltraceComponent-0" style="position:absolute;left:600px;top:0;width:500px">
  <div class="calltrace-scroll" style="height:${PANE_PX}px;overflow:auto">
    ${NAMES.map((n, i) => `<div class="calltrace-call-line" style="height:${ROW_PX}px"><span class="call-text">${n} #${i}</span><span class="call-args"></span></div>`).join("")}
  </div>
</div>
</body></html>`;

const browser = await chromium.launch({
  executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH || undefined,
});
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 } });
  await page.setContent(page_html);
  const read = async () => (await page.evaluate(
    `(() => { const root = (${readSurface.toString()})();
       const names = (role, child) => (root.children.find((c) => c.role === role)?.children ?? [])
         .filter((c) => c.role === child).map((c) => c.props.name);
       return { variables: names("variables", "variable"), calls: names("call-trace", "call") }; })()`)) as
    { variables: string[]; calls: string[] };

  let r = await read();
  console.log(`at the top: ${r.variables.length} variables, ${r.calls.length} calls read`);
  check(r.variables.length >= 6 && r.variables.length <= 7, `the State pane reads the ${PANE_PX / ROW_PX} rows it shows (${r.variables.length})`);
  check(!r.variables.includes("left"), "`left`, below the State pane's last row, is not read");
  check(r.calls.length >= 6 && r.calls.length <= 7, `the Call Trace pane reads the rows it shows (${r.calls.length})`);
  check(!r.calls.includes("left"), "a call below the Call Trace pane's last row is not read");

  await page.evaluate(`for (const s of document.querySelectorAll(".state-scroll, .calltrace-scroll")) s.scrollTop = 1e6`);
  r = await read();
  console.log(`scrolled to the end: ${r.variables.length} variables, ${r.calls.length} calls read`);
  check(r.variables.includes("left") && !r.variables.includes("EXPRESSIONS"), "scrolled to the end, `left` is read and the first row is not");
  check(r.calls.includes("left") && !r.calls.includes("EXPRESSIONS"), "scrolled to the end, the call is read and the first is not");
} finally {
  await browser.close();
}

if (failures > 0) {
  console.log(`FAIL: clipped-rows: ${failures} check(s)`);
  process.exit(1);
}
console.log("PASS: clipped-rows");
