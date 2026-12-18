/**
 * plat68-diff13-desktop.spec.ts — PLAT-68 DIFF-13 (Base-Keymaps KL-6), the
 * desktop's column: the REAL Electron front-end, on the `calc` recording
 * with a real engine, is held to the same answers as the terminal and GPUI.
 *
 * `diff13/answers-<base>.json` are the population `src/frontend/tui/tests/
 * test_plat68_diff13.nim` derives from the four bases' tables (and asserts is
 * current): per situation and base, with and without the population's
 * `keybindings.json`, every key's `KeyboardEvent` fields on a US layout and
 * the shared router's resolution for the declared scope path under the
 * desktop's delivery. Both halves of the gate are asserted here:
 *
 *   * the SCOPE PATH the desktop's own producer reads off the DOM focus chain
 *     (`ui/key_router.desktopScopePath`) equals the situation's declared one;
 *   * every key, built as a real `KeyboardEvent` and named by the listener's
 *     own decoder (`canonicalKeyOfEvent` → `key_event_names`), resolves as
 *     declared, through a COPY of the live router (`window.__ctKeymapProbe`,
 *     the desktop's counterpart of GPUI's `--window-ops=probe:`), with this
 *     renderer's own facts (`desktopFacts`).
 *
 * THE DRIVER, not the product: the event fields (a keyboard's part), and how
 * each situation is reached — a real click in the editor, `Ctrl+P` and
 * `Ctrl+E` as real key presses, and a list pane focused by `focus()` on its
 * scope element (a click on one of its rows would also run the row).
 * No mocks: the real app, the real `ct`, a real engine.
 */

import * as fs from "fs";
import * as path from "path";

import { expect } from "@playwright/test";
import { test } from "../../lib/fixtures";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");
const prefix = process.env.PLAT68_DESKTOP_PREFIX ?? "";
// One file per base (`diff13/answers-<base>.json`); the situations and the
// population's `keybindings.json` are the same in all four.
const answerFiles = ["cua", "emacs", "vim", "kakoune"].map((b) => JSON.parse(
  fs.readFileSync(path.join(__dirname, "diff13", `answers-${b}.json`), "utf8")));
const answers = {
  keybindings: answerFiles[0].keybindings,
  situations: answerFiles[0].situations,
  probes: answerFiles.flatMap((f: any) =>
    f.probes.map((p: any) => ({ ...p, base: f.base }))),
};

function recording(prefixName: string): string {
  const cache = process.env.PLAT68_FIXTURES_DIR ??
    path.join(repoRoot, "test-logs", "tui-fixtures");
  const hits = fs.existsSync(cache)
    ? fs.readdirSync(cache).filter((e) => e.startsWith(prefixName + "-")).sort()
    : [];
  if (hits.length === 0) {
    throw new Error(
      `DIFF-13: the '${prefixName}' recording is not in test-logs/tui-fixtures/; ` +
        "run the tui lane once (its fixture provider records it).",
    );
  }
  return path.join(cache, hits[hits.length - 1]);
}

function normalised(p: string): string {
  return p.split(" / ").map((e) =>
    e.startsWith("editor:editor:") ? "editor:editor:<source>" : e).join(" / ");
}

async function dismissPluginDialogs(page: any) {
  // The agent-activity plugin opens a modal <dialog> that intercepts pointer
  // events, preventing clicks from reaching Monaco.  Close any such dialog
  // before attempting a pointer action.
  await page.evaluate(() => {
    document.querySelectorAll<HTMLDialogElement>(
      "dialog[open][data-ct-plugin-dialog]",
    ).forEach((d) => d.close());
  });
}

async function caretInEditor(page: any) {
  // A real click inside a line's visible content (see
  // plat68b-desktop-keys.spec.ts for why the centre of a `.view-line` is not).
  await dismissPluginDialogs(page);
  const target = await page.waitForFunction(() => {
    const lines = Array.from(
      document.querySelectorAll(".monaco-editor .view-lines > .view-line"),
    ) as HTMLElement[];
    for (let index = 0; index < lines.length; index++) {
      const lineBox = lines[index].getBoundingClientRect();
      const content = lines[index].closest(".monaco-editor")
        ?.querySelector(".monaco-scrollable-element")
        ?.getBoundingClientRect();
      if (!content) continue;
      const left = Math.max(lineBox.left, content.left);
      const right = Math.min(lineBox.right, content.right);
      const top = Math.max(lineBox.top, content.top);
      const bottom = Math.min(lineBox.bottom, content.bottom);
      if (right - left < 2 || bottom - top < lineBox.height - 0.5) continue;
      return {
        index,
        x: left + Math.min(8, (right - left) / 2) - lineBox.left,
        y: (top + bottom) / 2 - lineBox.top,
      };
    }
    return null;
  }, undefined, { timeout: 120_000 });
  const { index, x, y } = await target.jsonValue();
  await page.locator(".monaco-editor .view-lines > .view-line").nth(index)
    .click({ position: { x, y } });
  await page.waitForFunction(() => {
    const a = document.activeElement as HTMLElement | null;
    return !!a && !!a.closest("[data-scope-kind='editor']");
  }, undefined, { timeout: 20_000 });
}

// Focus a pane's non-button child and dispatch a Space keydown in a single
// synchronous evaluate.  Retries (like focusPane) until focus is confirmed
// inside the pane BEFORE dispatching, so Monaco's setTimeout(0) cannot steal
// focus between the .focus() call and the keydown event.
async function pressSpaceOnPane(page: any, kind: string) {
  const deadline = Date.now() + 5_000;
  while (Date.now() < deadline) {
    const dispatched: boolean = await page.evaluate((k: string) => {
      const pane = document.querySelector(
        `[data-scope-kind='pane'][data-scope-id='${k}']`,
      ) as HTMLElement | null;
      if (!pane) return false;
      const body = pane.querySelector(
        "[tabindex]:not([role='button'])",
      ) as HTMLElement | null;
      const target = body ?? pane;
      target.focus();
      // Verify focus landed in the pane and not on a button before dispatching.
      // If focus did not land (pane not yet rendered / focus stolen), return
      // false so the caller retries.
      const a = document.activeElement as Element | null;
      const inPane = !!a && !!a.closest(`[data-scope-kind='pane'][data-scope-id='${k}']`);
      const notButton = !a || a.getAttribute("role") !== "button";
      if (!inPane || !notButton) return false;
      // Dispatch synchronously while document.activeElement is still in the
      // pane — no timer can fire until this evaluate block returns.
      // Check selected row's aria-expanded before and after
      const beforeAriaExpanded = document.querySelector('.calltrace-call-line.event-selected [role="button"].toggle-call')?.getAttribute('aria-expanded');
      const before = (globalThis as any).__ctKeyTrace?.slice?.() ?? null;
      const ev = new KeyboardEvent("keydown", {
        key: " ",
        code: "Space",
        keyCode: 32,
        which: 32,
        bubbles: true,
        cancelable: true,
      });
      let onKeyDownCalled = false;
      const spy = (e: Event) => { onKeyDownCalled = true; };
      window.addEventListener("keydown", spy, true);
      target.dispatchEvent(ev);
      window.removeEventListener("keydown", spy, true);
      const after = (globalThis as any).__ctKeyTrace?.slice?.() ?? null;
      const activeAfter = document.activeElement;
      const afterAriaExpanded = document.querySelector('.calltrace-call-line.event-selected [role="button"].toggle-call')?.getAttribute('aria-expanded');
      console.error(`[pressSpaceOnPane] kind=${k} target=${target.tagName}.${target.className} activeEl_at_dispatch=${activeAfter?.tagName}.${activeAfter?.className} windowListenerFired=${onKeyDownCalled} beforeTrace=${JSON.stringify(before)} afterTrace=${JSON.stringify(after)} beforeAria=${beforeAriaExpanded} afterAria=${afterAriaExpanded}`);
      return true;
    }, kind);
    if (dispatched) return;
    await page.waitForTimeout(50);
  }
  throw new Error(`pressSpaceOnPane("${kind}"): could not confirm pane focus within 5 s`);
}

async function focusPane(page: any, kind: string) {
  // Programmatic `.focus()` works correctly when called via `page.evaluate`,
  // but not inside `waitForFunction` (a Playwright/CDP quirk where focus
  // events do not resolve within the polling callback).  Use an explicit
  // evaluate + poll loop instead.  On each tick we (re)apply focus to the
  // first focusable non-button descendant of the pane scope element — the
  // `.calltrace-view` or similar container — which avoids landing on a
  // `role="button"` toggle that would prevent `list.toggle-expand` routing.
  const deadline = Date.now() + 5_000;
  while (Date.now() < deadline) {
    const ok: boolean = await page.evaluate((k: string) => {
      const pane = document.querySelector(
        `[data-scope-kind='pane'][data-scope-id='${k}']`) as HTMLElement | null;
      if (!pane) return false;
      const a = document.activeElement as Element | null;
      const isInsidePane = !!a && !!a.closest(`[data-scope-kind='pane'][data-scope-id='${k}']`);
      const isNotButton = !a || a.getAttribute('role') !== 'button';
      if (!isInsidePane || !isNotButton) {
        const body = pane.querySelector('[tabindex]:not([role="button"])') as HTMLElement | null;
        (body ?? pane).focus();
      }
      const a2 = document.activeElement as Element | null;
      return !!a2 && !!a2.closest(`[data-scope-kind='pane'][data-scope-id='${k}']`) &&
        a2.getAttribute('role') !== 'button';
    }, kind);
    if (ok) return;
    await page.waitForTimeout(50);
  }
  throw new Error(`focusPane("${kind}"): focus did not land inside the pane within 5 s`);
}

async function reach(page: any, recipe: string) {
  switch (recipe) {
    case "calltrace":
    case "state":
    case "eventLog":
      // Pressing Escape while a GoldenLayout pane scope element holds focus
      // moves focus to a tab-header button that then blocks programmatic focus
      // on the next pane.  leave() already cleaned up palette/writable states,
      // so Escape is not needed here.
      await focusPane(page, recipe);
      break;
    case "editor":
      await page.keyboard.press("Escape");
      await caretInEditor(page);
      break;
    case "palette":
      await page.keyboard.press("Escape");
      await caretInEditor(page);
      await page.keyboard.press("Control+Shift+KeyP");   // CUA: palette.open-commands
      await page.waitForFunction(
        () => !!(globalThis as any).data?.ui?.commandPalette?.active,
        undefined, { timeout: 20_000 });
      break;
    case "writable":
      await page.keyboard.press("Escape");
      await caretInEditor(page);
      await page.keyboard.press("Control+KeyE");
      await page.waitForFunction(
        () => (globalThis as any).data?.ui?.readOnly === false,
        undefined, { timeout: 20_000 });
      break;
    default:
      throw new Error(`no recipe '${recipe}'`);
  }
}

async function leave(page: any, recipe: string) {
  if (recipe === "palette") await page.keyboard.press("Escape");
  if (recipe === "writable") {
    await caretInEditor(page);
    await page.keyboard.press("Control+KeyE");
  }
}

test.setTimeout(900_000);

test.describe("PLAT-68 DIFF-13: the desktop answers every key as the rule does", () => {
  test.use({
    sourcePath: recording("calc"),
    launchMode: "trace-folder",
    codetracerPrefixOverride: prefix,
  });

  test("every situation's path and every key's resolution", async ({ ctPage }) => {
    await ctPage.waitForSelector(".calltrace-view .call-text", { timeout: 120_000 });
    const failures: string[] = [];
    let compared = 0;
    let wrong = 0;
    const tally = new Map<string, number>();
    for (let si = 0; si < answers.situations.length; si++) {
      const s = answers.situations[si];
      await reach(ctPage, s.desktop);
      const groups = new Map<string, any[]>();
      for (const p of answers.probes) {
        if (p.situation !== si) continue;
        const k = `${p.base}|${p.user}`;
        if (!groups.has(k)) groups.set(k, []);
        groups.get(k)!.push(p);
      }
      for (const [k, probes] of groups) {
        const [base, user] = k.split("|");
        const reply = JSON.parse(await ctPage.evaluate(
          (req: string) => (globalThis as any).__ctKeymapProbe(req),
          JSON.stringify({
            base,
            keybindings: user === "true" ? answers.keybindings : "",
            events: probes.map((p: any) => ({
              key: p.key, code: p.code, ctrlKey: p.ctrlKey,
              shiftKey: p.shiftKey, altKey: p.altKey, metaKey: p.metaKey,
            })),
          })));
        if (normalised(reply.path) !== s.path) {
          failures.push(`${s.name} (${k}): desktop path ${reply.path}; declared ${s.path}`);
        }
        probes.forEach((p: any, i: number) => {
          compared++;
          const want = `${p.chord} -> ${p.expected}`;
          if (reply.answers[i] !== want) {
            wrong++;
            const t = `${s.name} (${k})`;
            tally.set(t, (tally.get(t) ?? 0) + 1);
            if (wrong <= 40) {
              failures.push(`${s.name} (${k}): ${reply.answers[i]}; the rule: ${want}`);
            }
          }
        });
      }
      await leave(ctPage, s.desktop);
    }
    console.log(`DIFF-13 desktop: ${compared} keys compared, ${wrong} differ`);
    for (const [t, n] of tally) console.log(`  ${n} differ in ${t}`);
    expect(compared).toBe(answers.probes.length);
    expect(failures).toEqual([]);
    expect(wrong).toBe(0);
  });

  // The resolution above says Space is `list.toggle-expand` in these panes;
  // this is what the desktop then RUNS, where only the focus decides it.
  test("Space folds the selected call only where the focus is on the pane", async ({ ctPage }) => {
    const toggle = "[role='button'].toggle-call";
    const held = ctPage.locator(`.calltrace-call-line:has(${toggle})`);
    await held.first().waitFor({ timeout: 120_000 });
    // The call the program is stopped in is the selected one. Not a click: its
    // jump re-marks the current call later, over a key pressed meanwhile.
    const selected = ctPage.locator(`.calltrace-call-line.event-selected ${toggle}`);
    await expect(selected).toHaveCount(1, { timeout: 20_000 });
    const opposite = (v: string | null) => (v === "true" ? "false" : "true");
    const start = await selected.getAttribute("aria-expanded");

    // Press Space on the calltrace pane to fold/unfold the selected call.
    // CDP keyboard.press cannot be used here because Monaco steals focus via
    // setTimeout(0) between focusPane() and the press — the window capture
    // listener then reads document.activeElement as Monaco's textarea and
    // routes to Monaco instead of the calltrace.  Dispatch inside a single
    // evaluate so the focus and the event are synchronous, before any timer.
    // Extra diagnostic: hook into ipcRenderer to monitor if collapse command is sent
    await ctPage.evaluate(() => {
      (window as any).__ctIpcSent = [];
      const ipc = (window as any).require?.('electron')?.ipcRenderer;
      if (ipc) {
        const origSend = ipc.send.bind(ipc);
        ipc.send = function(channel: string, ...args: any[]) {
          const str = JSON.stringify(args).substring(0, 150);
          if (str.includes('collapse') || str.includes('ct/') || channel.includes('ct')) {
            (window as any).__ctIpcSent.push(`${channel}: ${str}`);
          }
          return origSend(channel, ...args);
        };
      } else {
        (window as any).__ctIpcSent = ['no-ipc'];
      }
    });

    // Extra diagnostic: check DOM structure of the calltrace view
    const domCheck = await ctPage.evaluate(() => {
      const pane = document.querySelector("[data-scope-kind='pane'][data-scope-id='calltrace']");
      const view = document.querySelector('.calltrace-view.isonim-calltrace');
      const selectedRow = document.querySelector('.calltrace-call-line.event-selected');
      return {
        hasPane: !!pane,
        hasView: !!view,
        viewParentClasses: (view?.parentElement as HTMLElement)?.className?.substring(0, 80) ?? 'none',
        viewParentScope: (view?.parentElement as HTMLElement)?.getAttribute('data-scope-kind') ?? 'none',
        viewParentScopeId: (view?.parentElement as HTMLElement)?.getAttribute('data-scope-id') ?? 'none',
        viewInsidePane: !!view?.closest("[data-scope-kind='pane'][data-scope-id='calltrace']"),
        rowInsidePane: !!selectedRow?.closest("[data-scope-kind='pane'][data-scope-id='calltrace']"),
        rowInsidePaneAny: !!selectedRow?.closest("[data-scope-kind='pane']"),
      };
    });
    console.error(`[domCheck] ${JSON.stringify(domCheck)}`);

    // Check selectedEntry state before Space
    const selState = await ctPage.evaluate(() => {
      const selectedRow = document.querySelector('.calltrace-call-line.event-selected') as HTMLElement | null;
      return {
        hasSelectedRow: !!selectedRow,
        selectedRowIndex: selectedRow?.getAttribute('data-index') ?? 'no-attr',
        toggleAriaExpanded: selectedRow?.querySelector('[role="button"].toggle-call')?.getAttribute('aria-expanded') ?? 'no-toggle',
      };
    });
    console.error(`[selState] ${JSON.stringify(selState)}`);

    await pressSpaceOnPane(ctPage, "calltrace");
    await ctPage.waitForTimeout(500);
    const wsSent = await ctPage.evaluate(() => (window as any).__ctIpcSent ?? []);
    console.error(`[ws-sent] ${JSON.stringify(wsSent)}`);
    const diagCheck = await ctPage.evaluate(() => ({
      toggleDiag: (window as any).__ctToggleDiag ?? "not-set",
      toggleSelectedDiag: (window as any).__ctToggleSelectedDiag ?? "not-set",
      toggleExpandDiag: (window as any).__ctToggleExpandDiag ?? "not-set",
      requestWindowDiag: (window as any).__ctRequestWindowDiag ?? "not-set",
    }));
    console.error(`[diag] ${JSON.stringify(diagCheck)}`);
    // Log aria-expanded every 200ms for 3 seconds to see if it ever changes
    for (let i = 0; i < 15; i++) {
      await ctPage.waitForTimeout(200);
      const v = await selected.getAttribute("aria-expanded");
      console.error(`[aria-check] ${i*200}ms: aria-expanded=${v}`);
      if (v !== start) break;
    }
    await expect(selected).toHaveAttribute("aria-expanded", opposite(start), { timeout: 20_000 });
    await pressSpaceOnPane(ctPage, "calltrace");
    await expect(selected).toHaveAttribute("aria-expanded", start ?? "", { timeout: 20_000 });

    // Another row's own toggle: Space is ITS click, not the selected call's.
    // A later row, so that folding it cannot hide the selected one.
    const other = ctPage.locator(`.calltrace-call-line.event-selected ~ .calltrace-call-line ${toggle}`).first();
    const otherStart = await other.getAttribute("aria-expanded");
    const otherKey = await other.evaluate((el: Element) =>
      el.closest(".calltrace-call-line")!.getAttribute("data-call-key"));
    // Same reasoning: focus the button and dispatch Space in one evaluate so
    // the window capture listener reads role="button" on document.activeElement
    // and skips list.toggle-expand; isonim_activation then fires button.click().
    await other.evaluate((el: Element) => {
      (el as HTMLElement).focus();
      el.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: " ",
          code: "Space",
          keyCode: 32,
          which: 32,
          bubbles: true,
          cancelable: true,
        }),
      );
    });
    await expect(ctPage.locator(`.calltrace-call-line[data-call-key='${otherKey}'] ${toggle}`))
      .toHaveAttribute("aria-expanded", opposite(otherStart), { timeout: 20_000 });
    await expect(selected).toHaveAttribute("aria-expanded", start ?? "");

    // The Files tree is a tree pane too; the call trace was pressed last.
    await held.first().dispatchEvent("mousedown");
    await pressSpaceOnPane(ctPage, "fileTree");
    await ctPage.waitForTimeout(1_000);
    await expect(selected).toHaveAttribute("aria-expanded", start ?? "");
  });
});
