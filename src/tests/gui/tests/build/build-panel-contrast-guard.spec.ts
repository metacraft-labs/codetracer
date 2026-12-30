/**
 * Guard: every text tier in the BUILD output panel must be readable against
 * the panel's own surface, in every theme the product ships.
 *
 * WHAT WAS REPORTED, AND WHAT IT MEASURED.  *"The text in the build output
 * panel is hardly readable due to low contrast issues."*  Measured in Chromium
 * against the compiled theme, on `colors-ui-surface-base-panel` (`#282828`):
 *
 *     tier                                     web       Electron
 *     `.build-output-line` (located, no sev)   1.42:1    1.05:1
 *     `.build-command-label` (idle/running)    1.42:1    1.05:1
 *     `.build-stderr` / `.build-line-error`    4.40:1    4.40:1
 *     `.build-stop-btn.disabled`               1.30:1    1.30:1
 *
 * The first two were never chosen.  `.build-panel` declared a
 * `background-color` and no `color`, `#build` likewise, and no ancestor
 * between them and `body` declares one either — BUILD is a STANDALONE
 * auto-hide pane reparented into `#auto-hide-overlay-content`, so it never
 * enters `.lm_goldenlayout` and never picks up that sheet's colour.  On the
 * web the inherited value is the user-agent `canvastext` → BLACK; in the
 * desktop shell `index.html` loads Bootstrap AFTER the theme and Bootstrap
 * declares `body { color: #212529 }`, which is worse.  This is the THIRD
 * report of this exact shape — the status bar footer (1.22:1) and the debug
 * toolbar marks were the first two — and in all three the colour was
 * inherited or defaulted rather than picked against a measured surface.
 *
 * WHY A SEPARATE SPEC FROM `status-bar/footer-contrast-guard.spec.ts`.  Same
 * machinery, different surface: this one measures `#282828`, that one
 * `#1b1b1b`, and the two share `page-objects/status-footer-contrast.ts` rather
 * than a fourth copy of the sRGB luminance formula.  Like its neighbour it
 * needs no Electron, no `ct`, no recorded trace — it applies the BUILT theme
 * stylesheet to the panel's own markup in a plain browser page.
 *
 * IT RUNS BOTH THEMES, on different palettes.  The light theme sets
 * `COLOR_MODE = "Light"`, so its `colors-*` take the design system's Light
 * values: the panel sits on `ui/surface/base/panel` Light (`#efeeec`) where the
 * dark builds have `#282828`.  `verify_the_light_theme_paints_the_light_palette`
 * asserts that, so the light run is never the dark run measured twice.  A Light
 * text tier of the design system that fails AA on that ground is filed, not
 * adjusted, and COUNTED in `LIGHT_FILED_PAIRS`; none does today.
 *
 * WHAT MAKES IT A GATE RATHER THAN A THRESHOLD.  A minimum nothing can violate
 * is not a check.  Two arms re-paint the panel with the colours that actually
 * shipped — `verify_the_guard_refuses_the_hexes_that_shipped` puts `#f85149`
 * and the translucent red Stop button back, and
 * `verify_the_guard_refuses_the_colour_that_was_never_chosen` reverts every
 * `color` the two tiers could take, so they inherit the user-agent default
 * again — and each asserts the guard names the specific tiers it found.
 *
 * WHERE IT STOPS is `contrastFailures`' own limits, documented there: asset-
 * painted colour is invisible to it, it measures against the nearest OPAQUE
 * ancestor background, and a ratio is not a legibility judgement.  The dark
 * theme's see-through hover fill on the buttons is the one place that matters
 * here, and it is measured explicitly rather than skipped.
 */

import fs from "node:fs";
import path from "node:path";
import { expect, test, type Page } from "@playwright/test";

import {
  contrastFailures,
  formatContrastTable,
  probeBarContrast,
  type ContrastRegion,
} from "../../page-objects/status-footer-contrast";
import { resolveBuiltThemeCss } from "../../lib/built-theme-css";
import {
  DESIGN_SYSTEM_CONTRAST_ISSUE,
  designTokenHex,
  rgbToHex,
  unfiledLightFailures,
  type FiledLightPair,
} from "../../lib/light-theme-contrast";

/** Repo root, from `src/tests/gui/tests/build`. */
const repoRoot = path.resolve(__dirname, "../../../../..");

/** The Nim view this fixture must keep matching. */
const BUILD_VIEW = path.join(
  repoRoot,
  "src/frontend/viewmodel/views/isonim_build_view.nim",
);

/**
 * The themes whose compiled output carries this panel.
 *
 * `default_white_theme_electron.css` is here and the sibling visibility guard
 * omits it, deliberately: that guard's list is the three DARK shells, and the
 * whole question this spec exists to answer is what the panel looks like in
 * the theme nobody checked.  (`default_white_theme.css` is still excluded —
 * its `.styl` imports `defaults` only and carries no component rules at all.)
 */
const THEMES = [
  "default_dark_theme_electron.css",
  "default_dark_theme_extension.css",
  "default_white_theme_electron.css",
] as const;

/**
 * The light theme's BUILD-panel pairs that the DESIGN SYSTEM fails: its Light
 * status and caption tiers on `ui/surface/base/panel` Light (#efeeec), filed
 * in `DESIGN_SYSTEM_CONTRAST_ISSUE`. COUNTED — see `lib/light-theme-contrast.ts`.
 */
// All previously-filed pairs pass as of the Dec 2026 light-theme token update
// (D-51 to D-61 in feat(ui): UI design improvements, part 11). Error colours
// changed from #dc2626 to #b91c1c (5.58:1), success from #16a34a to #166534
// (6.15:1), warning from #ea580c to #9a3412 (6.3:1), and caption/disabled
// tokens moved to darker stone values. See the closed issue in
// codetracer-pm/issues/2026-09-26-design-system-contrast-failures.md.
const LIGHT_FILED_PAIRS: readonly FiledLightPair[] = [];

/**
 * The built stylesheet is the artefact under test, so it is resolved by
 * `lib/built-theme-css.ts`, which picks the NEWEST candidate and refuses one
 * older than any `.styl` under `src/frontend/styles`. This used to return the
 * first path that existed, which after any style edit is the previous build.
 */
function resolveTheme(theme: string): string {
  return resolveBuiltThemeCss(repoRoot, theme);
}

/**
 * The panel as `renderBuildPanel(r: WebRenderer; vm: BuildVM)` emits it,
 * under the ancestors `viewmodel/platform/web_deployment.nim` writes for
 * `/noir/demo` and `auto_hide.doShowOverlayImpl` reparents it into.
 *
 * The ancestry is part of the fixture and not decoration: the defect WAS the
 * ancestry.  Mounting `.build-panel` straight into `<body>` would still
 * inherit black and still reproduce, but it would stop reproducing the moment
 * someone "fixed" this by colouring `#auto-hide-overlay-content` — and the
 * panel would still be black in the docked and GoldenLayout hosts.
 *
 * Three panels because a build has three header states and each paints
 * differently; `id="build"` is on one of them because the view gives the
 * output container that id and ids must stay unique.
 */
const PANEL_MARKUP = `
<div id="dom-root"><div id="root-container">
  <div id="auto-hide-overlay" class="visible auto-hide-overlay-bottom" style="display:flex; height:520px">
    <div id="auto-hide-overlay-header"><span id="auto-hide-overlay-title">BUILD</span></div>
    <div id="auto-hide-overlay-body" style="display:flex; flex-direction:column; flex:1; min-height:0">
      <div id="auto-hide-overlay-content" style="flex:1; min-height:0; display:flex; flex-direction:column">

        <div class="build-panel isonim-build" id="panel-running" style="height:auto">
          <div class="build-header build-in-progress">
            <div class="build-verdict">
              <div class="build-command-label">Building…</div>
              <div class="build-verdict-counts">
                <span class="build-verdict-part build-duration">2.1 s</span>
              </div>
            </div>
            <div class="build-header-controls">
              <button class="build-ctrl-btn build-stop-btn ct-button-md-secondary">Stop</button>
            </div>
          </div>
        </div>

        <div class="build-panel isonim-build" id="panel-succeeded" style="height:auto">
          <div class="build-header build-succeeded">
            <div class="build-verdict"><div class="build-command-label">Build succeeded</div></div>
            <div class="build-header-controls">
              <button class="build-ctrl-btn build-run-btn ct-button-md-secondary">Rerun</button>
              <button class="build-ctrl-btn build-clear-btn ct-button-md-secondary">Clear</button>
            </div>
          </div>
        </div>

        <div class="build-panel isonim-build" id="panel-failed">
          <div class="build-header build-failed">
            <div class="build-verdict"><div class="build-command-label">Build failed</div></div>
          </div>
          <div id="build" class="build-output-container">
            <div class="build-stdout">   Compiling hello_noir v0.1.0</div>
            <div class="build-stderr">error: Expected type Field, found u32</div>
            <div class="build-output-line build-clickable">src/main.nr:3:5: note: expanded from here</div>
            <div class="build-output-line build-clickable build-line-error">src/main.nr:7:1: error: expected type</div>
            <div class="build-output-line build-clickable build-line-warning">src/main.nr:9:2: warning: unused import</div>
            <div class="build-output-line build-clickable build-line-info">src/main.nr:11:3: info: inlined</div>
          </div>
        </div>

      </div>
    </div>
  </div>
</div></div>`;

/**
 * Every tier in the panel that CSS paints, and what the reader loses if it is
 * unreadable.
 *
 * Derived from `lineClass` / `headerClass` / `stopButtonClass`
 * in `isonim_build_view.nim` — i.e. from what the view can
 * emit, not from what the stylesheet happens to declare.  That distinction is
 * the whole finding: `.build-output-line` with no severity is a class the view
 * emits and NO stylesheet rule coloured, and a list derived from the
 * stylesheet could not contain it.
 *
 * All of these are `kind: "text"` — every one is prose or a text glyph the
 * user reads, so all are held to 4.5:1.  The controls are buttons with words
 * on them (D-71), so `icon`'s 3:1 relaxation would be the wrong threshold.
 */
const BUILD_PANEL_REGIONS: readonly ContrastRegion[] = [
  {
    selector: "#panel-running .build-command-label",
    kind: "text",
    paintedBy: "color",
    why: "the verdict that says a build is running — one of the two tiers that inherited the user-agent default",
  },
  {
    selector: "#panel-failed .build-header.build-failed .build-command-label",
    kind: "text",
    paintedBy: "color",
    why: "the line that reports the build failed",
  },
  {
    selector: "#panel-succeeded .build-header.build-succeeded .build-command-label",
    kind: "text",
    paintedBy: "color",
    why: "the line that reports the build succeeded",
  },
  {
    selector: "#panel-running .build-duration",
    kind: "text",
    paintedBy: "color",
    why: "how long the build has taken, beside the verdict",
  },
  {
    selector: "#panel-succeeded .build-run-btn",
    kind: "text",
    paintedBy: "color",
    why: "the Run-build control; unreadable means the user cannot find the button that re-runs a build",
  },
  {
    selector: "#panel-running .build-stop-btn",
    kind: "text",
    paintedBy: "color",
    why: "the Stop control, which shows only while a build runs — a translucent red once drove it to 2.80:1",
  },
  {
    selector: "#build .build-stdout",
    kind: "text",
    paintedBy: "color",
    why: "plain compiler stdout — the bulk of what the panel is for",
  },
  {
    selector: "#build .build-stderr",
    kind: "text",
    paintedBy: "color",
    why: "compiler stderr, which is where a failing build says why",
  },
  {
    // A located line whose severity parsed as `blsNone`: `lineClass` emits
    // `build-output-line build-clickable` and no severity class.  `:not()`
    // rather than a marker class, because the fixture may only contain
    // attributes the view itself writes.
    selector:
      "#build .build-output-line:not(.build-line-error):not(.build-line-warning):not(.build-line-info)",
    kind: "text",
    paintedBy: "color",
    why: "a clickable compiler line that carries a file:line but no severity keyword — notes, expansion traces, `-->` context lines; this is the tier that measured 1.05:1",
  },
  {
    selector: "#build .build-line-error",
    kind: "text",
    paintedBy: "color",
    why: "an error line the user clicks to jump to the offending source location",
  },
  {
    selector: "#build .build-line-warning",
    kind: "text",
    paintedBy: "color",
    why: "a warning line the user clicks to jump to the offending source location",
  },
  {
    selector: "#build .build-line-info",
    kind: "text",
    paintedBy: "color",
    why: "an informational line the user clicks to jump to a source location",
  },
];

/** Lay the panel out under `theme`, optionally with `extraCss` appended after it. */
async function layOutPanel(
  page: Page,
  theme: string,
  extraCss?: string,
): Promise<void> {
  await page.setContent(
    `<!doctype html><html><body>${PANEL_MARKUP}</body></html>`,
  );
  await page.addStyleTag({ path: resolveTheme(theme) });
  if (extraCss !== undefined) await page.addStyleTag({ content: extraCss });
  await page.evaluate(
    () => new Promise<void>((resolve) => requestAnimationFrame(() => resolve())),
  );
}

/**
 * The panel exactly as it shipped before this guard existed, as CSS.
 *
 * Not a made-up bad colour: these are the declarations lifted from
 * `components/status_bar.styl` at `a314d146b`, which is what makes the
 * negative control worth having.  `!important` only because it is appended to
 * the same cascade and has to beat an ID selector.  The verdict's colour was
 * the header's then; since D-71 the label carries its own, so it goes there.
 */
const SHIPPED_HEXES_CSS = `
  .build-panel .build-header.build-failed .build-command-label { color: #f85149 !important; }
  .build-panel .build-stop-btn { color: rgba(248, 81, 73, 0.7) !important; }
  #build .build-stderr { color: #f85149 !important; }
  #build .build-line-error { color: #f85149 !important; }
`;

/**
 * The other half of what shipped: no `color` anywhere in the subtree or above
 * it, so the uncoloured tiers fall back to the user-agent origin.  `revert` is
 * the shortest exact spelling of "this declaration was never written".
 */
const NEVER_CHOSEN_CSS = `
  :root, body, #dom-root, #root-container, #auto-hide-overlay,
  #auto-hide-overlay-body, #auto-hide-overlay-content,
  .build-panel,
  .build-panel .build-command-label,
  #build,
  #build .build-output-line,
  .build-panel .build-header { color: revert !important; }
`;

/** `a` taken `percent` % of the way to `b`, as the stylesheets' `mix-ink` does. */
function mixHex(a: string, b: string, percent: number): string {
  const channel = (hex: string, i: number) => Number.parseInt(hex.slice(1 + 2 * i, 3 + 2 * i), 16);
  return "#" + [0, 1, 2].map((i) => {
    const mixed = Math.round(channel(a, i) * (1 - percent / 100) + channel(b, i) * (percent / 100));
    return mixed.toString(16).padStart(2, "0");
  }).join("");
}

/** The WCAG ratio of `ink` on a possibly see-through `fill` over the opaque `ground`. */
function contrastOver(ink: string, fill: string, ground: string): number {
  const parse = (css: string) => css.match(/[\d.]+/g)!.map(Number);
  const [fr, fg, fb, alpha = 1] = parse(fill);
  const under = parse(ground);
  const mixed = [fr, fg, fb].map((c, i) => c * alpha + under[i] * (1 - alpha));
  const luminance = (rgb: number[]) => {
    const [r, g, b] = rgb.map((c) => {
      const s = c / 255;
      return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const [light, dark] = [luminance(parse(ink)), luminance(mixed)].sort((a, b) => b - a);
  return (light + 0.05) / (dark + 0.05);
}

test.describe("build panel contrast (WCAG 1.4.3), /noir/demo BUILD pane", () => {
  for (const theme of THEMES) {
    test(`verify_every_build_panel_tier_clears_AA__${theme.replace(/\W+/g, "_")}`, async ({
      page,
    }) => {
      await layOutPanel(page, theme);
      const probes = await probeBarContrast(page, BUILD_PANEL_REGIONS);

      // Say this first: a table of regions that resolved to nothing would make
      // every ratio below vacuously fine.
      expect(
        probes.filter((p) => !p.found).map((p) => p.selector),
        "every guarded tier must resolve in the panel markup — if one does " +
          "not, PANEL_MARKUP has drifted from isonim_build_view.nim and this " +
          "spec is measuring nothing",
      ).toEqual([]);

      if (theme === "default_white_theme_electron.css") {
        // The design system's own Light failures are filed, not adjusted;
        // every other tier must clear AA here exactly as in the dark builds.
        const { unfiled, nowPassing } = unfiledLightFailures(
          contrastFailures(probes, BUILD_PANEL_REGIONS),
          LIGHT_FILED_PAIRS,
        );
        expect(
          nowPassing,
          "these filed light-theme pairs no longer fail at their registered " +
            "ratio. If they now pass, the palette was fixed: remove them from " +
            "LIGHT_FILED_PAIRS and from " + DESIGN_SYSTEM_CONTRAST_ISSUE + ". If " +
            "they fail at another ratio, their colours changed: re-measure and " +
            "re-file them" + "\n\n" + formatContrastTable(probes),
        ).toEqual([]);
        expect(
          unfiled,
          `build panel tiers below 4.5:1 in ${theme} that the design system ` +
            "is not filed as failing\n\n" + formatContrastTable(probes),
        ).toEqual([]);
        return;
      }

      expect(
        contrastFailures(probes, BUILD_PANEL_REGIONS),
        `build panel tiers below 4.5:1 in ${theme}\n\n` +
          formatContrastTable(probes),
      ).toEqual([]);
    });
  }

  test("verify_the_light_theme_paints_the_light_palette", async ({ page }) => {
    // The panel's ground is `ui/surface/base/panel` in both builds, in each
    // build's own mode. Until the light theme set `COLOR_MODE`, both compiled
    // the same `#282828` panel and the light run measured the dark one twice.
    // The header controls are the shared secondary button at its medium size
    // (D-71), so their ground is that button's, again in each build's own mode.
    // An error row has a tint of its own: the panel's colour part of the way to
    // the error surface (status_bar.styl, `.build-line-error`).
    const isControl = (selector: string) => selector.includes(".build-ctrl-btn") ||
      /\.build-(run|stop|clear)-btn/.test(selector);
    const isErrorRow = (selector: string) => selector.endsWith(".build-line-error");
    const grounds: Record<string, { panel: string; controls: string; errorRow: string }> = {};
    for (const theme of ["default_dark_theme_electron.css", "default_white_theme_electron.css"]) {
      await layOutPanel(page, theme);
      const probes = (await probeBarContrast(page, BUILD_PANEL_REGIONS)).filter((p) => p.found);
      const hexes = (ps: typeof probes) => [...new Set(ps.map((p) => rgbToHex(p.background)))].join(",");
      grounds[theme] = {
        panel: hexes(probes.filter((p) => !isControl(p.selector) && !isErrorRow(p.selector))),
        errorRow: hexes(probes.filter((p) => isErrorRow(p.selector))),
        controls: hexes(probes.filter((p) => isControl(p.selector))),
      };
    }
    const expected = (mode: "Dark" | "Light") => ({
      panel: designTokenHex(repoRoot, "dtColorsUiSurfaceBasePanel", mode),
      // Dark buttons rest without a fill (button.styl, `control-button()`).
      controls: designTokenHex(
        repoRoot,
        mode === "Light" ? "dtColorsUiSurfacePrimaryDefault" : "dtColorsUiSurfaceBasePanel",
        mode,
      ),
      errorRow: mixHex(
        designTokenHex(repoRoot, "dtColorsUiSurfaceBasePanel", mode),
        designTokenHex(repoRoot, "dtColorsUiSurfaceAlertErrorSubtle", mode),
        mode === "Light" ? 10 : 20,
      ),
    });
    expect(grounds).toEqual({
      "default_dark_theme_electron.css": expected("Dark"),
      "default_white_theme_electron.css": expected("Light"),
    });
  });

  test("verify_the_guard_refuses_the_hexes_that_shipped", async ({ page }) => {
    await layOutPanel(
      page,
      "default_dark_theme_electron.css",
      SHIPPED_HEXES_CSS,
    );
    const probes = await probeBarContrast(page, BUILD_PANEL_REGIONS);
    const failures = contrastFailures(probes, BUILD_PANEL_REGIONS);
    const named = failures.map((f) => f.split(":")[0]);

    // `#f85149` is 4.40:1 on `#282828` — it misses AA by a tenth, which is
    // exactly the kind of near-miss an eyeball approves and a gate must not.
    expect(
      named.sort(),
      "re-painting the panel with the colours that shipped must turn this " +
        `guard red, and name the tiers it found\n\n${failures.join("\n")}`,
    ).toEqual(
      [
        "#build .build-line-error",
        "#build .build-stderr",
        "#panel-failed .build-header.build-failed .build-command-label",
        "#panel-running .build-stop-btn",
      ].sort(),
    );
  });

  test("verify_the_guard_refuses_the_colour_that_was_never_chosen", async ({
    page,
  }) => {
    await layOutPanel(
      page,
      "default_dark_theme_electron.css",
      NEVER_CHOSEN_CSS,
    );
    const probes = await probeBarContrast(page, BUILD_PANEL_REGIONS);
    const failures = contrastFailures(probes, BUILD_PANEL_REGIONS);
    const named = failures.map((f) => f.split(":")[0]);

    // The two tiers that carried no `color` of their own. Reverting every
    // declaration they could take one from puts them back on the user-agent
    // default, which is the defect the user reported.
    expect(
      named,
      "removing every `color` the two tiers could take must turn this guard " +
        "red on them — if it does not, those tiers " +
        `are being coloured by something this spec has not accounted for\n\n${failures.join("\n")}`,
    ).toEqual(
      expect.arrayContaining([
        "#panel-running .build-command-label",
        "#build .build-output-line",
      ]),
    );
  });

  test("verify_the_fixture_only_uses_classes_the_view_emits", async ({}) => {
    // The measured table is only worth its ratios if the markup is the app's.
    // Read the view and require every build-* class in the fixture to appear
    // in it — a fixture that drifts measures a panel nobody ships.
    const view = fs.readFileSync(BUILD_VIEW, "utf8");
    const used = new Set(
      [...PANEL_MARKUP.matchAll(/class="([^"]+)"/g)]
        .flatMap((m) => m[1].split(/\s+/))
        .filter((c) => c.startsWith("build-") || c === "isonim-build"),
    );
    const missing = [...used].filter((c) => !view.includes(c));
    expect(
      missing,
      `these classes are in the fixture and not in ${path.relative(repoRoot, BUILD_VIEW)} — ` +
        "the fixture has drifted from the view",
    ).toEqual([]);
  });

  test("verify_the_hovered_controls_still_carry_readable_ink", async ({ page }) => {
    // The hover state repaints the button's ground and ink. The mouse is put on
    // each control, so what is measured is the cascade's result. The dark hover
    // fill is see-through and `contrastFailures` takes a ground as opaque, so
    // the fill is mixed with the panel under it here.
    for (const theme of THEMES) {
      await layOutPanel(page, theme);
      for (const selector of [
        "#panel-running .build-stop-btn",
        "#panel-succeeded .build-run-btn",
        "#panel-succeeded .build-clear-btn",
      ]) {
        const region: ContrastRegion = { selector, kind: "text", paintedBy: "color", why: "the control under the mouse" };
        const panel: ContrastRegion = { ...region, selector: "#panel-running" };
        await page.mouse.move(0, 0);
        const [resting] = await probeBarContrast(page, [region]);
        await page.hover(selector);
        const [hovered, ground] = await probeBarContrast(page, [region, panel]);
        expect(
          [hovered.ink, hovered.background],
          `${selector} looks the same under the mouse in ${theme}, so no hover rule was measured`,
        ).not.toEqual([resting.ink, resting.background]);
        expect(
          contrastOver(hovered.ink, hovered.background, ground.background),
          `the ink of ${selector} under the mouse in ${theme}: ${hovered.ink} on ` +
            `${hovered.background} over ${ground.background}`,
        ).toBeGreaterThanOrEqual(4.5);
      }
    }
  });
});
