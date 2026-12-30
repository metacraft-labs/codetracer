/**
 * Regression guards for CodeTracer UI polish upgrades in real Chromium against
 * the compiled Dark and Light theme stylesheets:
 *   1. Omniscience loop-iteration value-change flash:
 *      - uses design-system information accent (no hardcoded indigo, no boxy
 *        inset border),
 *      - inner value sub-spans are transparent (and `.code-editor` name half
 *        animates back to its resting ground) for 0.0 RGB jump on class removal,
 *      - negative `animation-delay` seamlessly continues mid-flight DOM redraws.
 *   2. Variables panel clutter reduction:
 *      - no inline `.value-type` badges; type surfaces in tooltips,
 *      - `.value-history-button` is always shown, in the row's flow right
 *        after the value (D-97: no hover-only buttons), and hovering a row
 *        does not reflow the value text.
 *   3. Status bar `.test-movement` overlap fix:
 *      - stays in DOM with live text and non-zero box for harness compatibility,
 *        but never visually renders or collides with `#auto-hide-bottom-strip`
 *        (`BUILD`) at split-screen widths (`1376px`).
 */
import * as path from "node:path";
import { expect, test, type Page } from "@playwright/test";
import { resolveBuiltThemeCss } from "../../lib/built-theme-css";

const repoRoot = path.resolve(__dirname, "../../../../..");

const THEMES = [
  { name: "dark", file: "default_dark_theme_electron.css" },
  { name: "light", file: "default_white_theme_electron.css" },
] as const;

function parseRgb(color: string): [number, number, number, number] {
  const m = color.match(
    /rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/,
  );
  if (!m) throw new Error(`Unexpected CSS color: ${color}`);
  return [
    Number(m[1]),
    Number(m[2]),
    Number(m[3]),
    m[4] === undefined ? 1 : Number(m[4]),
  ];
}

function rgbDist(
  a: [number, number, number, number],
  b: [number, number, number, number],
): number {
  return Math.max(
    Math.abs(a[0] - b[0]),
    Math.abs(a[1] - b[1]),
    Math.abs(a[2] - b[2]),
  );
}

async function mountWithTheme(
  page: Page,
  themeFile: string,
  bodyHtml: string,
): Promise<void> {
  await page.setContent(`<!doctype html><html><body>${bodyHtml}</body></html>`);
  await page.addStyleTag({ path: resolveBuiltThemeCss(repoRoot, themeFile) });
  await page.evaluate(
    () => new Promise<void>((resolve) => requestAnimationFrame(() => resolve())),
  );
}

for (const theme of THEMES) {
  test.describe(`UI polish regressions (${theme.name})`, () => {
    test("omniscience value-change flash uses design tokens, transparent sub-spans, seamless mid-flight delay, and 0.0 RGB jump at end", async ({
      page,
    }) => {
      await mountWithTheme(
        page,
        theme.file,
        `
        <div class="code-editor" style="padding: 24px;">
          <div id="chip-changed" class="ct-omni-value flow-parallel-value">
            <span class="flow-parallel-value-name">debit</span>
            <span class="flow-parallel-value-box flow-parallel-value-before">0</span>
            <span class="flow-parallel-value-name flow-dual-arrow">=&gt;</span>
            <span class="flow-parallel-value-box flow-parallel-value-after">610</span>
          </div>
          <div id="chip-calm" class="ct-omni-value flow-parallel-value">
            <span class="flow-parallel-value-name">min_reserve</span>
            <span class="flow-parallel-value-box">50</span>
          </div>
        </div>
        `,
      );

      // Measure exact resting RGB values before animation starts.
      const resting = await page.evaluate(() => {
        const chip = document.getElementById("chip-changed")!;
        return {
          chipBg: getComputedStyle(chip).backgroundColor,
          chipShadow: getComputedStyle(chip).boxShadow,
          nameBg: getComputedStyle(chip.querySelector(".flow-parallel-value-name")!)
            .backgroundColor,
          beforeBg: getComputedStyle(chip.querySelector(".flow-parallel-value-before")!)
            .backgroundColor,
          arrowBg: getComputedStyle(chip.querySelector(".flow-dual-arrow")!)
            .backgroundColor,
          afterBg: getComputedStyle(chip.querySelector(".flow-parallel-value-after")!)
            .backgroundColor,
        };
      });

      // Sample at 12% peak (~114ms), 45% mid-flight (~428ms), and 100% end (950ms)
      // using negative animation-delay + paused playState for deterministic inspection.
      const sampleAt = async (elapsedMs: number) =>
        page.evaluate((ms) => {
          const chip = document.getElementById("chip-changed")!;
          chip.classList.remove("ct-omni-value-changed");
          chip.style.animationPlayState = "paused";
          chip.style.animationDelay = `-${ms}ms`;
          void chip.offsetWidth;
          chip.classList.add("ct-omni-value-changed");
          const nameEl = chip.querySelector(
            ".flow-parallel-value-name:not(.flow-dual-arrow)",
          ) as HTMLElement;
          nameEl.style.animationPlayState = "paused";
          const beforeEl = chip.querySelector(".flow-parallel-value-before")!;
          const arrowEl = chip.querySelector(".flow-dual-arrow")!;
          const afterEl = chip.querySelector(".flow-parallel-value-after")!;
          return {
            chipBg: getComputedStyle(chip).backgroundColor,
            chipShadow: getComputedStyle(chip).boxShadow,
            nameBg: getComputedStyle(nameEl).backgroundColor,
            beforeBg: getComputedStyle(beforeEl).backgroundColor,
            arrowBg: getComputedStyle(arrowEl).backgroundColor,
            afterBg: getComputedStyle(afterEl).backgroundColor,
          };
        }, elapsedMs);

      const restChip = parseRgb(resting.chipBg);
      const restName = parseRgb(resting.nameBg);

      const peak = await sampleAt(114);
      const mid = await sampleAt(450);
      const end = await sampleAt(950);

      const peakChip = parseRgb(peak.chipBg);
      const midChip = parseRgb(mid.chipBg);
      const endChip = parseRgb(end.chipBg);
      const endName = parseRgb(end.nameBg);

      // 1. No boxy inset outline during flash.
      expect(peak.chipShadow).toBe("none");

      // 2. All inner value sub-spans are transparent during flash.
      expect(parseRgb(peak.beforeBg)[3]).toBe(0);
      expect(parseRgb(peak.arrowBg)[3]).toBe(0);
      expect(parseRgb(peak.afterBg)[3]).toBe(0);

      // 3. Peak clearly tints with cool blue/information accent (blue channel rises most)
      // and is strictly stronger than mid-flight, which is strictly stronger than resting.
      const distPeak = rgbDist(peakChip, restChip);
      const distMid = rgbDist(midChip, restChip);
      expect(distPeak).toBeGreaterThanOrEqual(15);
      expect(distMid).toBeGreaterThan(2);
      expect(distMid).toBeLessThan(distPeak);

      // 4. At 100% (950ms), both chip and `.code-editor` name half match resting RGB with 0.0 jump.
      expect(rgbDist(endChip, restChip)).toBe(0);
      expect(rgbDist(endName, restName)).toBe(0);
    });

    test("variables panel always shows the value-history button beside its value (D-97), without reflow on hover, and omits inline .value-type", async ({
      page,
    }) => {
      await page.setViewportSize({ width: 420, height: 480 });
      await mountWithTheme(
        page,
        theme.file,
        `
        <div class="component-container active-state state-component isonim-state" style="width: 300px; height: 320px;">
          <div class="variables-toolbar"></div>
          <div id="gdb-evaluate" class="watch-input-container">
            <form><input type="text" id="watch-0" class="ct-input-panel ct-fill-available watch-input" placeholder="Enter a watch expression"></form>
          </div>
          <div class="loading-indicator" style="display: none;">Loading...</div>
          <div class="value-components-container">
            <div class="empty-overlay" style="display: none;"></div>
            <div>
              <div id="row-short" class="value-expanded value-expanded-name border-value-0" data-variable-name="x" data-variable-path="x" data-variable-type="int">
                <div class="value-expanded-atom-parent">
                  <div class="value-name-container">
                    <span class="value-name" title="Type: int">x: </span>
                  </div>
                  <div>
                    <span class="value-view">
                      <span class="value-expanded-text" title="Type: int" data-ct-cell="variables|x|value" data-ct-type="int">42</span>
                      <button class="value-history-button ct-button-image-xs-secondary ct-ml-2" id="value-history" title="Show or hide value history" aria-expanded="false"></button>
                    </span>
                  </div>
                </div>
              </div>
              <div id="row-long" class="value-expanded value-expanded-name border-value-0" data-variable-name="payload" data-variable-path="payload" data-variable-type="string">
                <div class="value-expanded-atom-parent">
                  <div class="value-name-container">
                    <span class="value-name" title="Type: string">payload: </span>
                  </div>
                  <div>
                    <span class="value-view">
                      <span class="value-expanded-text" title="Type: string" data-ct-cell="variables|payload|value" data-ct-type="string">"settlement_batch_0x9f3a_verified_with_extra_detail"</span>
                      <button class="value-history-button ct-button-image-xs-secondary ct-ml-2" id="value-history" title="Show or hide value history" aria-expanded="false"></button>
                    </span>
                  </div>
                </div>
              </div>
              <div id="row-expanded" class="value-expanded value-expanded-name border-value-0" data-variable-name="shield" data-variable-path="shield" data-variable-type="Field">
                <div class="value-expanded-atom-parent">
                  <div class="value-name-container">
                    <span class="value-name" title="Type: Field">shield: </span>
                  </div>
                  <div>
                    <span class="value-view">
                      <span class="value-expanded-text" title="Type: Field&#10;10000 (0x2710)" data-ct-cell="variables|shield|value" data-ct-type="Field">10000</span>
                      <button class="value-history-button ct-button-image-xs-secondary ct-ml-2" id="value-history" title="Show or hide value history" aria-expanded="true"></button>
                    </span>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
        `,
      );

      // No inline .value-type badges
      expect(await page.locator(".isonim-state .value-type").count()).toBe(0);

      // D-97: every history button is shown at rest, in the row's flow, right
      // after its value -- never hidden until hover, never pinned to the edge.
      const restMetrics = await page.evaluate(() =>
        ["row-short", "row-long", "row-expanded"].map((id) => {
          const btn = document.querySelector(`#${id} .value-history-button`)!;
          const val = document.querySelector(`#${id} .value-expanded-text`)!;
          const view = document.querySelector(`#${id} .value-view`)!;
          const b = btn.getBoundingClientRect();
          const v = val.getBoundingClientRect();
          const w = view.getBoundingClientRect();
          return {
            id,
            opacity: getComputedStyle(btn).opacity,
            pointer: getComputedStyle(btn).pointerEvents,
            position: getComputedStyle(btn).position,
            btnWidth: b.width,
            gap: b.left - v.right,
            btnInsideView: b.left >= w.left - 0.5 && b.right <= w.right + 0.5,
            valWidth: v.width,
          };
        }),
      );
      for (const m of restMetrics) {
        expect(m.opacity, m.id).toBe("1");
        expect(m.pointer, m.id).toBe("auto");
        expect(m.position, m.id).not.toBe("absolute");
        expect(m.btnWidth, m.id).toBeGreaterThan(0);
        // CONTROL_GAP (6px) after the value; the button never covers the value.
        expect(m.gap, m.id).toBeGreaterThanOrEqual(5.5);
        expect(m.gap, m.id).toBeLessThanOrEqual(6.5);
        expect(m.btnInsideView, m.id).toBe(true);
      }

      // Hovering a row does not move or resize its value (no reflow).
      const longRest = restMetrics.find((m) => m.id === "row-long")!;
      await page.locator("#row-long").hover();
      await page.waitForTimeout(150);
      const longHoverWidth = await page.evaluate(
        () => document.querySelector("#row-long .value-expanded-text")!.getBoundingClientRect().width,
      );
      expect(longHoverWidth).toBe(longRest.valWidth);
    });

    test("status bar .test-movement never visually renders or overlaps #auto-hide-bottom-strip at split-screen width (1376px)", async ({
      page,
    }) => {
      await page.setViewportSize({ width: 1376, height: 768 });
      await mountWithTheme(
        page,
        theme.file,
        `
        <div id="root-container">
          <footer>
            <div id="status" class="status-shell">
              <div id="active-notifications"></div>
              <div id="status-base">
                <div id="auto-hide-collapsed-icon-zone" class="collapsed-icon-zone"></div>
                <div id="file-info-status">
                  <span class="file-info-status-language status-inline">PHP</span>
                  <div class="separate-bar"></div>
                  <span class="file-info-status-encoding status-inline">UTF-8</span>
                  <span class="editor-cursor-position status-inline">Ln 14, Col 5</span>
                  <span id="operation-status"></span>
                </div>
                <div id="auto-hide-bottom-strip" class="auto-hide-bottom-strip has-tabs">
                  <div class="auto-hide-strip-tab active"><span class="auto-hide-strip-tab-label">BUILD</span></div>
                  <div class="auto-hide-strip-tab"><span class="auto-hide-strip-tab-label">PROBLEMS</span></div>
                  <div class="auto-hide-strip-tab"><span class="auto-hide-strip-tab-label">SEARCH RESULTS</span></div>
                  <div class="auto-hide-strip-tab"><span class="auto-hide-strip-tab-label">REQUESTS</span></div>
                </div>
                <span class="test-movement">2</span>
                <span class="status-right">
                  <span class="test-certificate-status status-inline test-certificate-none" role="status">
                    <span class="test-certificate-label">No certificates</span>
                  </span>
                </span>
              </div>
            </div>
          </footer>
        </div>
        `,
      );

      const probe = await page.evaluate(() => {
        const tm = document.querySelector("#status-base .test-movement") as HTMLElement;
        const strip = document.getElementById("auto-hide-bottom-strip") as HTMLElement;
        const tmRect = tm.getBoundingClientRect();
        const stripRect = strip.getBoundingClientRect();
        const cs = getComputedStyle(tm);
        const overlapsX = tmRect.left < stripRect.right && tmRect.right > stripRect.left;
        const overlapsY = tmRect.top < stripRect.bottom && tmRect.bottom > stripRect.top;
        return {
          text: (tm.textContent ?? "").trim(),
          display: cs.display,
          opacity: cs.opacity,
          pointerEvents: cs.pointerEvents,
          width: tmRect.width,
          height: tmRect.height,
          overlapsStrip: overlapsX && overlapsY,
        };
      });

      expect(probe.text).toBe("2");
      expect(probe.display).not.toBe("none");
      expect(probe.width).toBeGreaterThan(0);
      expect(probe.height).toBeGreaterThan(0);
      expect(probe.opacity).toBe("0");
      expect(probe.pointerEvents).toBe("none");
      expect(probe.overlapsStrip).toBe(false);
    });
  });
}
