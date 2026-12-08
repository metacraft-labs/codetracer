/**
 * Dragging splitters on the native layout renderer (`layoutRenderer:
 * native`) does what dragging them on GoldenLayout does, in Electron and in a
 * browser served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer. Each
 * runs the same real mouse drags on a splitter's drag handle — press, move in
 * steps, hold, release — and, while the pointer is held, records what the
 * drag draws (where the splitter is moved to, which elements carry
 * `lm_dragging`); after each release the layout is reduced to a snapshot
 * (`lib/layout-renderer-parity`). The GoldenLayout launch is the reference,
 * measured in the same run; the native launch must equal it after every
 * step:
 *
 *   1. the first row splitter, 150 px to the left;
 *   2. the first column splitter, 80 px down;
 *   3. the last row splitter, to the window's right edge (held at its
 *      limit: the pane after it keeps its minimum width);
 *   4. the last column splitter, to the window's top edge (held at its
 *      limit: a column's minimum height is 0);
 *   5. a press on the first row splitter moved 6 px and let go at once
 *      (under GoldenLayout's 10 px threshold and inside its 1800 ms hold:
 *      no drag, nothing changes). Its pointer events are dispatched in the
 *      page in one call, so the hold cannot elapse on a loaded host.
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording; every step is pointer input (step 5's
 * dispatched in the page, the others Playwright's).
 */

import { expect, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, settled, snapshot, still, type Snapshot,
} from "../../lib/layout-renderer-parity";

type Which = { kind: "horizontal" | "vertical"; last: boolean };
type Step = {
  name: string;
  splitter: Which;
  /** Where to move the pointer, from the handle's centre and the window's size. */
  to: (from: { x: number; y: number }, win: { w: number; h: number }) => { x: number; y: number };
  /** Pointer steps to the target (12 unless given). */
  moves?: number;
  /**
   * Press, move, read and release inside one synchronous page call: for a
   * step whose outcome depends on GoldenLayout's 1800 ms hold not elapsing,
   * which a loaded host cannot promise between separate Playwright calls.
   */
  synchronous?: boolean;
};

const steps: Step[] = [
  {
    name: "the first row splitter 150 px to the left",
    splitter: { kind: "horizontal", last: false },
    to: (f) => ({ x: f.x - 150, y: f.y }),
  },
  {
    name: "the first column splitter 80 px down",
    splitter: { kind: "vertical", last: false },
    to: (f) => ({ x: f.x, y: f.y + 80 }),
  },
  {
    name: "the last row splitter to the window's right edge",
    splitter: { kind: "horizontal", last: true },
    to: (f, w) => ({ x: w.w - 2, y: f.y }),
  },
  {
    name: "the last column splitter to the window's top edge",
    splitter: { kind: "vertical", last: true },
    to: (f) => ({ x: f.x, y: 2 }),
  },
  {
    name: "a 6 px press on the first row splitter",
    splitter: { kind: "horizontal", last: false },
    to: (f) => ({ x: f.x + 6, y: f.y }),
    // A press held 1800 ms becomes a drag without moving (GoldenLayout's
    // `DragListener` delay), and on a loaded host even one Playwright move and
    // a read took that long, on GoldenLayout itself: the pointer events are
    // dispatched in the page, in one call.
    synchronous: true,
  },
];

function handle(page: Page, which: Which) {
  const all = page.locator(`.lm_goldenlayout .lm_splitter.lm_${which.kind} > .lm_drag_handle`);
  return which.last ? all.last() : all.first();
}

/** A real drag of a splitter's handle; what it drew while held. */
async function drag(page: Page, step: Step) {
  const h = handle(page, step.splitter);
  const b = await h.boundingBox();
  if (!b) throw new Error(`no ${step.splitter.kind} splitter`);
  const from = { x: b.x + b.width / 2, y: b.y + b.height / 2 };
  const win = await page.evaluate(() => ({ w: window.innerWidth, h: window.innerHeight }));
  const to = step.to(from, win);
  if (step.synchronous) {
    return h.evaluate((el, [fx, fy, tx, ty]) => {
      const s = el.parentElement as HTMLElement;
      const ev = (type: string, x: number, y: number) => new PointerEvent(type, {
        bubbles: true, cancelable: true, isPrimary: true, pointerId: 1, pointerType: "mouse",
        button: 0, buttons: type === "pointerup" ? 0 : 1, clientX: x, clientY: y,
      });
      el.dispatchEvent(ev("pointerdown", fx, fy));
      document.dispatchEvent(ev("pointermove", tx, ty));
      const at = (v: string) => (v === "" ? null : Math.round(parseFloat(v) * 100) / 100);
      const held = {
        left: at(s.style.left), top: at(s.style.top),
        bodyDragging: document.body.classList.contains("lm_dragging"),
        splitterDragging: s.classList.contains("lm_dragging"),
      };
      document.dispatchEvent(ev("pointerup", tx, ty));
      const after = {
        bodyDragging: document.body.classList.contains("lm_dragging"),
        splitterDragging: s.classList.contains("lm_dragging"),
      };
      return { held, after };
    }, [from.x, from.y, to.x, to.y]);
  }
  await page.mouse.move(from.x, from.y);
  await page.mouse.down();
  await page.mouse.move(to.x, to.y, { steps: step.moves ?? 12 });
  const held = await h.evaluate((el) => {
    const s = el.parentElement as HTMLElement;
    const at = (v: string) => (v === "" ? null : Math.round(parseFloat(v) * 100) / 100);
    return {
      left: at(s.style.left),
      top: at(s.style.top),
      bodyDragging: document.body.classList.contains("lm_dragging"),
      splitterDragging: s.classList.contains("lm_dragging"),
    };
  });
  await page.mouse.up();
  const after = await h.evaluate((el) => {
    const s = el.parentElement as HTMLElement;
    return {
      bodyDragging: document.body.classList.contains("lm_dragging"),
      splitterDragging: s.classList.contains("lm_dragging"),
    };
  });
  return { held, after };
}

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: { shots: Snapshot[]; drawn: unknown[] } = { shots: [], drawn: [] };

  test.describe(deploymentMode, () => {
    test.describe.configure({ mode: "serial" });

    const launch = (renderer: string) => ({
      deploymentMode,
      sourcePath: "py_console_logs/main.py",
      launchMode: "trace" as const,
      launchEnv: { CODETRACER_LAYOUT_RENDERER: renderer },
    });

    test.describe(`${deploymentMode}: GoldenLayout (the reference)`, () => {
      test.use(launch("goldenlayout"));
      test("records what GoldenLayout's splitter drags do", async ({ ctPage }) => {
        await settled(ctPage);
        const start = await snapshot(ctPage);
        for (const step of steps) {
          reference.drawn.push(await drag(ctPage, step));
          await still(ctPage);
          reference.shots.push(await snapshot(ctPage));
        }
        // The reference exercised what the steps say: the first drags moved
        // their splitter while held, and the short press changed nothing.
        expect((reference.drawn[0] as any).held.left, steps[0].name).toBeLessThan(0);
        expect((reference.drawn[1] as any).held.top, steps[1].name).toBeGreaterThan(0);
        expect((reference.drawn[4] as any).held.bodyDragging, steps[4].name).toBe(false);
        expect(reference.shots[0], steps[0].name).not.toEqual(start);
        expect(reference.shots[4], steps[4].name).toEqual(reference.shots[3]);
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use(launch("native"));
      test("its splitter drags do what GoldenLayout's do", async ({ ctPage }) => {
        test.skip(reference.shots.length !== steps.length, "the GoldenLayout reference did not run");
        await settled(ctPage);
        await expectNative(ctPage);
        for (let i = 0; i < steps.length; i++) {
          const drawn = await drag(ctPage, steps[i]);
          expect(drawn, `${steps[i].name}: what the drag drew`).toEqual(reference.drawn[i]);
          await still(ctPage);
          expectSame(await snapshot(ctPage), reference.shots[i], steps[i].name);
        }
      });
    });
  });
}
