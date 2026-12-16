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
 * values: the panel sits on `ui/surface/base/panel` Light (`#e6e2db`) where the
 * dark builds have `#282828`.  `verify_the_light_theme_paints_the_light_palette`
 * asserts that, so the light run is never the dark run measured twice.  Some
 * of the design system's Light text tiers fail AA on that ground; those pairs
 * are filed, not adjusted, and COUNTED in `LIGHT_FILED_PAIRS`.
 *
 * WHAT MAKES IT A GATE RATHER THAN A THRESHOLD.  A minimum nothing can violate
 * is not a check.  Two arms re-paint the panel with the colours that actually
 * shipped — `verify_the_guard_refuses_the_hexes_that_shipped` puts `#f85149`
 * and the `opacity: 0.3` stop button back, and
 * `verify_the_guard_refuses_the_colour_that_was_never_chosen` reverts the base
 * `color` so the subtree inherits the user-agent default again — and each
 * asserts the guard names the specific tiers it found.
 *
 * WHERE IT STOPS is `contrastFailures`' own limits, documented there: asset-
 * painted colour is invisible to it, it measures against the nearest OPAQUE
 * ancestor background, and a ratio is not a legibility judgement.  The two
 * translucent hover scrims in this panel are the one place that matters here,
 * and they are measured explicitly rather than skipped.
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
 * status and caption tiers on `ui/surface/base/panel` Light (#e6e2db), filed
 * in `DESIGN_SYSTEM_CONTRAST_ISSUE`. COUNTED — see `lib/light-theme-contrast.ts`.
 */
const LIGHT_FILED_PAIRS: readonly FiledLightPair[] = [];

/**
 * The DARK themes' BUILD-panel pairs the design system fails, filed the same
 * way. D-71 put the design system's primary button (`ct-button-lg-primary`,
 * button.styl) in this panel for Jump to first error: its near-white label on
 * `ui/surface/action/primary` Dark (indigo #6366f1) is 4.03:1. The button and
 * its colours are the design system's, used across the app, so the pair is
 * filed rather than re-coloured here. COUNTED — see `lib/light-theme-contrast.ts`.
 */
const DARK_FILED_PAIRS: readonly FiledLightPair[] = [
  { selector: "#panel-failed .build-jump-btn", ratio: 4.03, measured: "ui/text/primary/body #f3f3f3 on ui/surface/action/primary #6366f1, 4.03:1" },
];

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
 * The panel as `renderBuildPanel(r: WebRenderer; vm: BuildVM)` emits it since
 * D-71 (the verdict bar, the folding steps), under the ancestors
 * `viewmodel/platform/web_deployment.nim` writes for `/noir/demo` and
 * `auto_hide.doShowOverlayImpl` reparents it into.
 *
 * The ancestry is part of the fixture and not decoration: the defect WAS the
 * ancestry.  Mounting `.build-panel` straight into `<body>` would still
 * inherit black and still reproduce, but it would stop reproducing the moment
 * someone "fixed" this by colouring `#auto-hide-overlay-content` — and the
 * panel would still be black in the docked and GoldenLayout hosts.
 *
 * Three panels because a build has three verdicts and each paints
 * differently: running (its History list open, a running and a waiting step),
 * succeeded, and failed (a passed step, the failed step open with its log, the
 * warnings row). `id="build"` is on the failed one because the view gives the
 * output container that id and ids must stay unique. Only what the view shows
 * in each state is here: Stop only while running, Rerun and Clear only after,
 * Jump to first error only after a failure.
 */
const PANEL_MARKUP = `
<div id="dom-root"><div id="root-container">
  <div id="auto-hide-overlay" class="visible auto-hide-overlay-bottom" style="display:flex; height:900px">
    <div id="auto-hide-overlay-header"><span id="auto-hide-overlay-title">BUILD</span></div>
    <div id="auto-hide-overlay-body" style="display:flex; flex-direction:column; flex:1; min-height:0">
      <div id="auto-hide-overlay-content" style="flex:1; min-height:0; display:flex; flex-direction:column">

        <div class="build-panel isonim-build" id="panel-running" style="height:auto">
          <div class="build-header build-in-progress">
            <div class="build-verdict">
              <span class="build-verdict-icon build-icon--info"></span>
              <div class="build-command-label">Building…</div>
              <div class="build-verdict-counts">
                <span class="build-verdict-part">step 2 of 3: Tests</span>
                <span class="build-verdict-part build-duration">1.2 s</span>
              </div>
            </div>
            <div class="build-header-controls">
              <button type="button" class="build-history-btn ct-button-lg-secondary" title="Show the build history">History</button>
              <button type="button" class="build-task-picker ct-button-lg-secondary" title="Choose a build task"><span class="build-task-label">check</span><span class="build-task-chevron"></span></button>
              <button type="button" class="build-ctrl-btn build-stop-btn ct-button-lg-secondary" title="Stop build">Stop</button>
            </div>
          </div>
          <div class="build-progress"><div class="build-progress-done" style="transform:scaleX(0.333)"></div></div>
          <div class="build-history-menu" style="display:block">
            <div class="build-history-item active" role="menuitem">Latest build</div>
            <div class="build-history-item" role="menuitem">#1 ruby tools/depot_check.rb — failed (exit code 1), 0.8s</div>
          </div>
          <div class="build-output-container">
            <div class="build-step build-step--running open">
              <div class="build-step-row" role="button" tabindex="0" aria-expanded="true">
                <span class="build-step-chevron open"></span><span class="build-step-icon build-icon--info"></span>
                <span class="build-step-title">Tests</span><span class="build-step-detail">minitest · running</span>
                <span class="build-step-spacer"></span><span class="build-step-time">0.6 s</span>
              </div>
              <div class="build-step-log"><div class="build-stdout" data-line="5"><span>Run options: --seed 4021</span></div></div>
            </div>
            <div class="build-step build-step--waiting">
              <div class="build-step-row">
                <span class="build-step-chevron"></span><span class="build-step-icon build-icon--none"></span>
                <span class="build-step-title">Step 3</span><span class="build-step-detail">waiting</span>
                <span class="build-step-spacer"></span><span class="build-step-time"></span>
              </div>
            </div>
          </div>
        </div>

        <div class="build-panel isonim-build" id="panel-succeeded" style="height:auto">
          <div class="build-header build-succeeded">
            <div class="build-verdict">
              <span class="build-verdict-icon build-icon--success"></span>
              <div class="build-command-label">Build succeeded</div>
              <div class="build-verdict-counts"><span class="build-verdict-part build-duration">0.4 s</span></div>
            </div>
            <div class="build-header-controls">
              <button type="button" class="build-ctrl-btn build-run-btn ct-button-lg-secondary" title="Run build (no re-record)">Rerun</button>
              <button type="button" class="build-ctrl-btn build-clear-btn ct-button-lg-secondary" title="Clear build output">Clear</button>
            </div>
          </div>
        </div>

        <div class="build-panel isonim-build" id="panel-failed">
          <div class="build-header build-failed">
            <div class="build-verdict">
              <span class="build-verdict-icon build-icon--error"></span>
              <div class="build-command-label">Build failed</div>
              <div class="build-verdict-counts">
                <span class="build-verdict-part build-verdict-part--error">2 errors</span>
                <span class="build-verdict-part build-verdict-part--warning">1 warning</span>
                <span class="build-verdict-part build-duration">0.8 s</span>
                <span class="build-verdict-part">exit code 1</span>
              </div>
            </div>
            <div class="build-header-controls">
              <button type="button" class="build-jump-btn ct-button-lg-primary">Jump to first error</button>
            </div>
          </div>
          <div id="build" class="build-output-container">
            <div class="build-step build-step--passed">
              <div class="build-step-row" role="button" tabindex="0" aria-expanded="false">
                <span class="build-step-chevron"></span><span class="build-step-icon build-icon--success"></span>
                <span class="build-step-title">Syntax</span><span class="build-step-detail">nargo check</span>
                <span class="build-step-spacer"></span><span class="build-step-time">0.1 s</span>
              </div>
            </div>
            <div class="build-step build-step--failed open">
              <div class="build-step-row" role="button" tabindex="0" aria-expanded="true">
                <span class="build-step-chevron open"></span><span class="build-step-icon build-icon--error"></span>
                <span class="build-step-title">Compile</span><span class="build-step-detail">nargo build · 2 errors</span>
                <span class="build-step-spacer"></span><span class="build-step-time">0.7 s</span>
              </div>
              <div class="build-step-log">
                <div class="build-stdout" data-line="3"><span>   Compiling hello_noir v0.1.0</span></div>
                <div class="build-stderr" data-line="4"><span>error: Expected type Field, found u32</span></div>
                <div class="build-output-line build-clickable" data-line="5" role="button" tabindex="0"><span>src/main.nr:3:5: note: expanded from here</span></div>
                <div class="build-output-line build-clickable build-line-error" data-line="6" role="button" tabindex="0" title="src/main.nr:7:1: error: expected type"><span class="build-line-icon"></span><span class="build-line-link">src/main.nr:7:1</span><span class="build-line-message">expected type</span></div>
                <div class="build-output-line build-clickable build-line-warning" data-line="7" role="button" tabindex="0" title="src/main.nr:9:2: warning: unused import"><span class="build-line-icon"></span><span class="build-line-link">src/main.nr:9:2</span><span class="build-line-message">unused import</span></div>
                <div class="build-output-line build-clickable build-line-info" data-line="8" role="button" tabindex="0"><span>src/main.nr:11:3: info: inlined</span></div>
              </div>
            </div>
            <div class="build-step build-warnings-group">
              <div class="build-step-row" role="button" tabindex="0" aria-expanded="false">
                <span class="build-step-chevron"></span><span class="build-step-icon build-icon--warning"></span>
                <span class="build-step-title">1 warning</span><span class="build-step-detail">in 1 file</span>
                <span class="build-step-spacer"></span><span class="build-step-time"></span>
              </div>
            </div>
          </div>
        </div>

      </div>
    </div>
  </div>
</div></div>`;

/** A text tier: prose the reader reads, held to 4.5:1 (3:1 when large). */
const tier = (selector: string, why: string): ContrastRegion =>
  ({ selector, kind: "text", paintedBy: "color", why });

/**
 * Every tier in the panel that CSS paints, and what the reader loses if it is
 * unreadable.
 *
 * Derived from what `isonim_build_view.nim` can emit (`headerClass`,
 * `verdictIconClass`, `stepIconClass`, `stopButtonClass`, `lineClass`,
 * `lineNodeOf`, `foldRowOf`) — not from what the stylesheet happens to
 * declare.  That distinction is the whole finding of the first report:
 * `.build-output-line` with no severity is a class the view emits and NO
 * stylesheet rule coloured, and a list derived from the stylesheet could not
 * contain it.
 *
 * All are `kind: "text"` — every one is words the user reads.  The verdict
 * bar's actions are labelled buttons since D-71 (words, not glyphs).
 */
const BUILD_PANEL_REGIONS: readonly ContrastRegion[] = [
  // The verdict bar, in each state.
  tier("#panel-running .build-command-label", "the verdict while a build runs (\"Building…\") — one of the two tiers that once inherited the user-agent default"),
  tier("#panel-running .build-verdict-part:not(.build-duration)", "which step a running build is in"),
  tier("#panel-running .build-duration", "how long the build has run"),
  tier("#panel-failed .build-header.build-failed .build-command-label", "the verdict of a failed build"),
  tier("#panel-failed .build-verdict-part--error", "how many errors the build reported"),
  tier("#panel-failed .build-verdict-part--warning", "how many warnings the build reported"),
  tier("#panel-failed .build-verdict-part:not(.build-verdict-part--error):not(.build-verdict-part--warning):not(.build-duration)", "the failed build's exit code"),
  tier("#panel-succeeded .build-header.build-succeeded .build-command-label", "the verdict of a build that succeeded"),
  tier("#panel-succeeded .build-duration", "how long the build took"),
  // Its actions.
  tier("#panel-running .build-history-btn", "History: the way to an earlier build"),
  tier("#panel-running .build-task-label", "the task the build runs, and the way to another"),
  tier("#panel-running .build-stop-btn", "Stop, the only action while a build runs"),
  tier("#panel-succeeded .build-run-btn", "Rerun: unreadable means the user cannot find the button that runs the build again"),
  tier("#panel-succeeded .build-clear-btn", "Clear"),
  tier("#panel-failed .build-jump-btn", "Jump to first error, the failure's main action, on the action fill"),
  // The History list, on its darker fill.
  tier("#panel-running .build-history-item:not(.active)", "an earlier build in the History list"),
  tier("#panel-running .build-history-item.active", "the build the pane shows, in the History list"),
  // The steps' rows.
  tier("#panel-failed .build-step--passed .build-step-title", "a passed step's name"),
  tier("#panel-failed .build-step--passed .build-step-detail", "a passed step's command"),
  tier("#panel-failed .build-step--passed .build-step-time", "how long a step took"),
  tier("#panel-failed .build-step--failed .build-step-title", "the failed step's name, on its red row"),
  tier("#panel-failed .build-step--failed .build-step-detail", "the failed step's command and error count, on its red row"),
  tier("#panel-failed .build-step--failed .build-step-time", "how long the failed step ran, on its red row"),
  tier("#panel-running .build-step--running .build-step-detail", "a running step's command"),
  tier("#panel-running .build-step--waiting .build-step-title", "a step not reached yet (dimmed, still read)"),
  tier("#panel-running .build-step--waiting .build-step-detail", "\"waiting\" — what a step not reached is doing"),
  tier("#panel-failed .build-warnings-group .build-step-title", "how many warnings the build printed"),
  // The log.
  tier("#build .build-stdout", "plain compiler stdout — the bulk of what the panel is for"),
  tier("#build .build-stderr", "compiler stderr, which is where a failing build says why"),
  // A located line whose severity parsed as `blsNone`: `lineClass` emits
  // `build-output-line build-clickable` and no severity class.  `:not()`
  // rather than a marker class, because the fixture may only contain
  // attributes the view itself writes.
  tier("#build .build-output-line:not(.build-line-error):not(.build-line-warning):not(.build-line-info)",
       "a clickable compiler line that carries a file:line but no severity keyword — notes, expansion traces, `-->` context lines; this is the tier that measured 1.05:1"),
  tier("#build .build-line-error .build-line-link", "an error's location, the link to the source, on the red tint"),
  tier("#build .build-line-error .build-line-message", "an error's message, on the red tint"),
  tier("#build .build-line-warning .build-line-link", "a warning's location, the link to the source"),
  tier("#build .build-line-warning .build-line-message", "a warning's message"),
  tier("#build .build-line-info", "an informational line the user clicks to jump to a source location"),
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
 * the same cascade and has to beat an ID selector.
 */
const SHIPPED_HEXES_CSS = `
  .build-panel .build-header.build-failed .build-command-label { color: #f85149 !important; }
  .build-panel .build-stop-btn { color: rgba(248, 81, 73, 0.7) !important; }
  #build .build-stderr { color: #f85149 !important; }
  #build .build-line-error .build-line-message { color: #f85149 !important; }
`;

/**
 * The other half of what shipped: no `color` anywhere in the subtree, so the
 * uncoloured tiers fall back to the user-agent origin.  `revert` is the
 * shortest exact spelling of "this declaration was never written".
 */
const NEVER_CHOSEN_CSS = `
  .build-panel,
  #build,
  #build .build-output-line,
  .build-panel .build-header,
  .build-panel .build-command-label,
  .build-panel .build-verdict-part { color: revert !important; }
`;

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

      // The dark themes: the same rule, against the dark filed pairs.
      const dark = unfiledLightFailures(
        contrastFailures(probes, BUILD_PANEL_REGIONS),
        DARK_FILED_PAIRS,
      );
      expect(
        dark.nowPassing,
        "these filed dark-theme pairs no longer fail at their registered " +
          "ratio: remove them from DARK_FILED_PAIRS (or re-measure them)\n\n" +
          formatContrastTable(probes),
      ).toEqual([]);
      expect(
        dark.unfiled,
        `build panel tiers below 4.5:1 in ${theme}\n\n` +
          formatContrastTable(probes),
      ).toEqual([]);
    });
  }

  test("verify_the_light_theme_paints_the_light_palette", async ({ page }) => {
    // The panel's ground is `ui/surface/base/panel` in both builds, in each
    // build's own mode. Until the light theme set `COLOR_MODE`, both compiled
    // the same `#282828` panel and the light run measured the dark one twice.
    // The verdict bar's secondary actions carry the shared button look
    // (button.styl `control-button()`): no fill of their own in the dark
    // builds (they sit on the panel), `ui/surface/primary/default` in the
    // light one. (D-71: the tiers on a ground of their own
    // — the History list's darker fill, the failed step's and an error line's
    // red tint, Jump to first error's action fill — are measured, not grouped.)
    const isControl = (selector: string) =>
      /\.build-(run|stop|clear|history)-btn|\.build-task-label/.test(selector);
    const onOwnGround = (selector: string) =>
      /build-history-item|build-step--failed|build-line-error|build-jump-btn/.test(selector);
    const grounds: Record<string, { panel: string; controls: string }> = {};
    for (const theme of ["default_dark_theme_electron.css", "default_white_theme_electron.css"]) {
      await layOutPanel(page, theme);
      const probes = (await probeBarContrast(page, BUILD_PANEL_REGIONS))
        .filter((p) => p.found && !onOwnGround(p.selector));
      const hexes = (ps: typeof probes) => [...new Set(ps.map((p) => rgbToHex(p.background)))].join(",");
      grounds[theme] = {
        panel: hexes(probes.filter((p) => !isControl(p.selector))),
        controls: hexes(probes.filter((p) => isControl(p.selector))),
      };
    }
    const expected = (mode: "Dark" | "Light") => ({
      panel: designTokenHex(repoRoot, "dtColorsUiSurfaceBasePanel", mode),
      controls: designTokenHex(repoRoot,
        mode === "Dark" ? "dtColorsUiSurfaceBasePanel" : "dtColorsUiSurfacePrimaryDefault", mode),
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
    // The filed design-system pair fails with or without the shipped hexes.
    const failures = unfiledLightFailures(
      contrastFailures(probes, BUILD_PANEL_REGIONS), DARK_FILED_PAIRS).unfiled;
    const named = failures.map((f) => f.split(":")[0]);

    // `#f85149` is 4.40:1 on `#282828` — it misses AA by a tenth, which is
    // exactly the kind of near-miss an eyeball approves and a gate must not.
    expect(
      named.sort(),
      "re-painting the panel with the colours that shipped must turn this " +
        `guard red, and name the tiers it found\n\n${failures.join("\n")}`,
    ).toEqual(
      [
        "#build .build-line-error .build-line-message",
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

    // The two tiers that carried no `color` of their own. Reverting the base
    // declaration puts them back on the user-agent default, which is the
    // defect the user reported.
    expect(
      named,
      "removing the base `color` must turn this guard red on exactly the " +
        "tiers that have no colour of their own — if it does not, those tiers " +
        `are being coloured by something this spec has not accounted for\n\n${failures.join("\n")}`,
    ).toEqual(
      expect.arrayContaining([
        "#panel-running .build-command-label",
        "#build .build-output-line",
      ]),
    );
    // (`#build .build-output-line` is the start of the no-severity tier's
    // selector: `failures` names a tier by the text before its first colon.)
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
    // A class the view spells in two halves — `"build-step--" & stateWord(…)`
    // — is in it when the prefix and the word are (`build-step--failed`).
    const emits = (c: string) => {
      if (view.includes(c)) return true;
      const m = /^(.+--)([a-z-]+)$/.exec(c);
      return m !== null && view.includes(m[1]) && view.includes(`"${m[2]}"`);
    };
    const missing = [...used].filter((c) => !emits(c));
    expect(
      missing,
      `these classes are in the fixture and not in ${path.relative(repoRoot, BUILD_VIEW)} — ` +
        "the fixture has drifted from the view",
    ).toEqual([]);
  });

  test("verify_the_hover_scrims_still_carry_readable_ink", async ({ page }) => {
    // The panel's hover backgrounds are the one place where
    // `contrastFailures`' "nearest opaque ancestor" rule would give a number
    // that is right about the ancestry and wrong about the pixels — a hover is
    // not the resting state it measures. So measure each against what it
    // composites to, with the ink of what it hovers, and do it here rather
    // than leaving a sentence saying they were considered. D-71: the History
    // list's rows (a translucent white over the list's darker fill) and a
    // step's row (an opaque mix); the verdict bar's buttons carry the shared
    // button look, whose hovers button.styl's own guard measures.
    await layOutPanel(page, "default_dark_theme_electron.css");
    const measured = await page.evaluate(() => {
      const lin = (c: number) => {
        const s = c / 255;
        return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
      };
      const parse = (v: string) => {
        const p = /rgba?\(([^)]+)\)/
          .exec(v)![1]
          .split(/[,\s/]+/)
          .filter(Boolean)
          .map(Number);
        return { r: p[0], g: p[1], b: p[2], a: p.length > 3 ? p[3] : 1 };
      };
      const lum = (c: { r: number; g: number; b: number }) =>
        0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);

      // Read the hover declarations out of the cascade rather than hardcoding
      // them, so a restyle of the scrim is measured and not ignored.
      const hoverOf = (selector: string) => {
        for (const sheet of Array.from(document.styleSheets)) {
          let rules: CSSRuleList;
          try {
            rules = sheet.cssRules;
          } catch {
            continue;
          }
          for (const rule of Array.from(rules)) {
            const r = rule as CSSStyleRule;
            if (r.selectorText === selector) {
              return {
                color: r.style.color,
                background: r.style.backgroundColor,
              };
            }
          }
        }
        return null;
      };

      // The ground under the hovered row: its nearest opaque ancestor.
      const groundOf = (el: Element) => {
        for (let n: Element | null = el.parentElement; n; n = n.parentElement) {
          const c = getComputedStyle(n).backgroundColor;
          if (parse(c).a === 1) return c;
        }
        return "rgb(0, 0, 0)";
      };

      const measureOne = (selector: string, rowSelector: string, inkSelector: string) => {
        const hover = hoverOf(selector);
        if (hover === null || hover.background === "") return null;
        const row = document.querySelector(rowSelector);
        const inkEl = document.querySelector(inkSelector);
        if (row === null || inkEl === null) return null;
        const base = parse(groundOf(row));
        const scrim = parse(hover.background);
        const composite = {
          r: scrim.r * scrim.a + base.r * (1 - scrim.a),
          g: scrim.g * scrim.a + base.g * (1 - scrim.a),
          b: scrim.b * scrim.a + base.b * (1 - scrim.a),
        };
        // The hover's own ink when it sets one, else the row's resting ink.
        const ink = parse(hover.color !== "" ? hover.color : getComputedStyle(inkEl).color);
        const lf = lum(ink);
        const lb = lum(composite);
        return {
          selector,
          ratio:
            Math.round(
              ((Math.max(lf, lb) + 0.05) / (Math.min(lf, lb) + 0.05)) * 100,
            ) / 100,
        };
      };

      return [
        measureOne(".build-panel .build-history-menu .build-history-item:hover",
                   "#panel-running .build-history-item:not(.active)",
                   "#panel-running .build-history-item:not(.active)"),
        measureOne('.build-panel .build-step-row[role="button"]:hover',
                   "#panel-failed .build-step--passed .build-step-row",
                   "#panel-failed .build-step--passed .build-step-title"),
      ].filter((x) => x !== null);
    });

    expect(
      measured.length,
      "both hover rules must be found in the compiled theme — if they are " +
        "not, this check is measuring nothing",
    ).toBe(2);
    for (const m of measured) {
      expect(
        m!.ratio,
        `${m!.selector}: ${m!.ratio}:1 against the colour its own translucent ` +
          "scrim composites to over the panel",
      ).toBeGreaterThanOrEqual(4.5);
    }
  });
});
