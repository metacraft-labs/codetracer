// word_wrap_in_browser_probe.mjs — drives a real tab against an assembled web
// bundle and reports, as JSON, what soft word wrap does in the browser build's
// editor: the configured default, the three ways to toggle it (Alt+Z, View >
// Word Wrap, the palette's View: Toggle Word Wrap), the menu's checkmark, and
// what a reload keeps.
//
// It MEASURES and does not judge; `word-wrap-in-browser.sh` owns the
// assertions, so the same probe can be run against a tree without the change
// and the two reports compared.
//
// "Wraps" is read the way a user sees it, never from the option alone: the
// long line's height on screen, from Monaco's own layout
// (`getTopForLineNumber(3) - getTopForLineNumber(2)`, in line heights). The
// option (`EditorOption.wordWrap`) is reported beside it, so a report can say
// which of the two moved.
//
// Usage: node word_wrap_in_browser_probe.mjs <url> [--shots <dir>]
import { chromium } from "playwright";

const url = process.argv[2];
const shotsIdx = process.argv.indexOf("--shots");
const shots = shotsIdx > 0 ? process.argv[shotsIdx + 1] : null;
if (!url) {
  console.error("usage: word_wrap_in_browser_probe.mjs <url> [--shots dir]");
  process.exit(2);
}

const LONG =
  "s = \"" +
  Array.from({ length: 6 }, () =>
    "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november",
  ).join(" ") +
  "\"";
const TEXT = "x = 1\n" + LONG + "\ny = 2\n";

const report = { url, faults: [], longLineLength: LONG.length };
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1500, height: 950 } });
// Each page error with the step it happened in and its first stack frames,
// so a report says which gesture raised it.
let phase = "load";
page.on("pageerror", (e) =>
  report.faults.push(
    `[${phase}] ` + String(e).slice(0, 160) + " @ " +
      String((e && e.stack) || "").split("\n").slice(1, 4).join(" | ").slice(0, 400),
  ),
);

async function mount(tag) {
  await page
    .waitForFunction(
      () =>
        !!document.getElementById("navigation-menu") &&
        !!window.monaco &&
        window.monaco.editor.getEditors().some((e) => e.getModel()),
      null,
      { timeout: 90000 },
    )
    .catch(() => {});
  await page.waitForTimeout(3000);
  report[tag] = await page.evaluate(() => ({
    navigationMenu: !!document.getElementById("navigation-menu"),
    menuRoot: !!document.getElementById("menu-root"),
    editors: window.monaco
      ? window.monaco.editor.getEditors().filter((e) => e.getModel()).length
      : 0,
  }));
}

// The editor a user is looking at: the largest one on screen with a model.
async function measure(fill) {
  return await page.evaluate(
    ({ fill, text }) => {
      const m = window.monaco;
      if (!m) return null;
      const eds = m.editor
        .getEditors()
        .filter((e) => e.getModel() && e.getDomNode() && e.getDomNode().isConnected);
      eds.sort(
        (a, b) =>
          b.getDomNode().getBoundingClientRect().height *
            b.getDomNode().getBoundingClientRect().width -
          a.getDomNode().getBoundingClientRect().height *
            a.getDomNode().getBoundingClientRect().width,
      );
      const ed = eds[0];
      if (!ed) return null;
      if (fill) {
        const model = ed.getModel();
        ed.executeEdits("word-wrap-probe", [
          { range: model.getFullModelRange(), text, forceMoveMarkers: true },
        ]);
        ed.setPosition({ lineNumber: 1, column: 1 });
        ed.revealLine(1);
        ed.layout();
      }
      const lh = ed.getOption(m.editor.EditorOption.lineHeight);
      const lines = ed.getModel().getLineCount();
      const rows2 =
        lines >= 3
          ? Math.round((ed.getTopForLineNumber(3) - ed.getTopForLineNumber(2)) / lh)
          : null;
      const rows1 =
        lines >= 2
          ? Math.round((ed.getTopForLineNumber(2) - ed.getTopForLineNumber(1)) / lh)
          : null;
      return {
        wordWrap: String(ed.getOption(m.editor.EditorOption.wordWrap)),
        line2: ed.getModel().getLineContent(Math.min(2, lines)).slice(0, 12),
        line2Length: ed.getModel().getLineLength(Math.min(2, lines)),
        rows1,
        rows2,
        width: Math.round(ed.getLayoutInfo().contentWidth),
        storage: (() => {
          try {
            return localStorage.getItem("ct-word-wrap");
          } catch (_) {
            return "unreadable";
          }
        })(),
      };
    },
    { fill, text: TEXT },
  );
}

async function settle() {
  await page.waitForTimeout(600);
}

async function focusEditor() {
  const box = await page.evaluate(() => {
    const m = window.monaco;
    const ed = m.editor
      .getEditors()
      .filter((e) => e.getModel() && e.getDomNode() && e.getDomNode().isConnected)
      .sort(
        (a, b) =>
          b.getDomNode().getBoundingClientRect().height -
          a.getDomNode().getBoundingClientRect().height,
      )[0];
    if (!ed) return null;
    ed.focus();
    const lines = ed.getDomNode().querySelector(".view-lines");
    const b = (lines || ed.getDomNode()).getBoundingClientRect();
    return { x: Math.round(b.x + 40), y: Math.round(b.y + 8) };
  });
  if (box) await page.mouse.click(box.x, box.y);
  await page.waitForTimeout(200);
}

// The View folder's Word Wrap row: { found, checked, x, y }.
async function openViewWordWrap() {
  const root = await page.evaluate(() => {
    const r = document.getElementById("menu-root");
    if (!r) return null;
    const b = r.getBoundingClientRect();
    return { x: Math.round(b.x + b.width / 2), y: Math.round(b.y + b.height / 2) };
  });
  if (!root) return { found: false, why: "no #menu-root" };
  await page.mouse.click(root.x, root.y);
  await page.waitForTimeout(700);
  const view = await page.evaluate(() => {
    const items = [...document.querySelectorAll("#menu-elements .ct-menu-item")];
    const v = items.find(
      (i) => i.classList.contains("menu-folder") && /^\s*View\b/.test(i.textContent),
    );
    if (!v) return { labels: items.map((i) => i.textContent.trim().slice(0, 20)) };
    const b = v.getBoundingClientRect();
    return { x: Math.round(b.x + b.width / 2), y: Math.round(b.y + b.height / 2) };
  });
  if (view.x === undefined) return { found: false, why: "no View folder", ...view };
  await page.mouse.move(view.x, view.y);
  await page.waitForTimeout(150);
  await page.mouse.move(view.x + 3, view.y);
  await page.waitForTimeout(700);
  return await page.evaluate(() => {
    const rows = [...document.querySelectorAll("[id^=menu-nested-elements] .ct-menu-item")];
    const it = rows.find((i) => {
      const l = i.querySelector(".ct-menu-item-label");
      return (l ? l.textContent : i.textContent).trim().startsWith("Word Wrap");
    });
    if (!it) return { found: false, why: "no Word Wrap row", rows: rows.length };
    const b = it.getBoundingClientRect();
    const check = it.querySelector(".ct-menu-item-check");
    return {
      found: true,
      checked: !!it.querySelector(".ct-menu-item-check.ct-menu-item-checked"),
      ariaChecked: check ? check.getAttribute("aria-checked") : null,
      glyph: check ? check.textContent : null,
      x: Math.round(b.x + b.width / 2),
      y: Math.round(b.y + b.height / 2),
    };
  });
}

try {
  await page.goto(url, { waitUntil: "domcontentloaded", timeout: 90000 });
  await mount("mounted");

  phase = "default";
  // 1. The default: the configuration's editor.wordWrap, "off".
  report.initial = await measure(true);
  await settle();
  report.initial = await measure(false);
  if (shots) await page.screenshot({ path: `${shots}/wrap-0-default.png` });

  phase = "altz";
  // 2. Alt+Z on, Alt+Z off.
  await focusEditor();
  await page.keyboard.press("Alt+z");
  await settle();
  report.altZOn = await measure(false);
  if (shots) await page.screenshot({ path: `${shots}/wrap-1-altz-on.png` });
  await page.keyboard.press("Alt+z");
  await settle();
  report.altZOff = await measure(false);

  phase = "menu";
  // 3. View > Word Wrap: unticked, a click wraps, then ticked.
  const before = await openViewWordWrap();
  report.menuBefore = before;
  if (before.found) {
    await page.mouse.click(before.x, before.y);
    await settle();
  }
  report.menuOn = await measure(false);
  if (shots) await page.screenshot({ path: `${shots}/wrap-2-menu-on.png` });
  report.menuAfter = await openViewWordWrap();
  if (shots) await page.screenshot({ path: `${shots}/wrap-3-menu-ticked.png` });
  await page.keyboard.press("Escape");
  await page.keyboard.press("Escape");
  await settle();

  phase = "palette";
  // 4. The palette's View: Toggle Word Wrap (off again).
  await focusEditor();
  await page.keyboard.press("Control+p");
  await page.waitForTimeout(800);
  await page.keyboard.type(":Toggle Word Wrap", { delay: 30 });
  await page.waitForTimeout(1000);
  report.palette = await page.evaluate(() => {
    const pal = document.querySelector("#command-view");
    const results = pal
      ? [...pal.querySelectorAll(".command-result:not(.empty)")].map((r) =>
          r.textContent.trim().slice(0, 60),
        )
      : [];
    return { open: !!pal, results };
  });
  const option = await page.evaluate(() => {
    const pal = document.querySelector("#command-view");
    if (!pal) return null;
    const r = [...pal.querySelectorAll(".command-result:not(.empty)")].find((x) =>
      x.textContent.includes("View: Toggle Word Wrap"),
    );
    if (!r) return null;
    const b = r.getBoundingClientRect();
    return { x: Math.round(b.x + Math.min(60, b.width / 2)), y: Math.round(b.y + b.height / 2) };
  });
  report.palette.optionFound = !!option;
  if (option) {
    await page.mouse.click(option.x, option.y);
    await settle();
  }
  report.paletteOff = await measure(false);

  phase = "reload";
  // 5. Ephemeral (the default): wrap on, then reload; the page comes back at
  //    the default and nothing was written to the page's storage.
  await focusEditor();
  await page.keyboard.press("Alt+z");
  await settle();
  report.beforeReload = await measure(false);
  await page.reload({ waitUntil: "domcontentloaded", timeout: 90000 });
  await mount("remounted");
  await measure(true);
  await settle();
  report.afterReload = await measure(false);
  if (shots) await page.screenshot({ path: `${shots}/wrap-4-after-reload.png` });
} catch (e) {
  report.faults.push("probe: " + String(e).slice(0, 300));
} finally {
  await browser.close();
}

process.stdout.write(JSON.stringify(report, null, 2) + "\n");
