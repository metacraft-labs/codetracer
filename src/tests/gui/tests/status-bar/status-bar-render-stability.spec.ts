/**
 * Status-bar render stability, bottom-strip contract, and console
 * cleanliness on a trace open.
 *
 * Covers the verification tests of Value-Origin-Tracking milestones M46,
 * M47 and M48.  All three are about the same thing from different angles:
 * whether what the GUI suite observes during a trace open is trustworthy.
 *
 * **M46.**  `StatusComponent.requestStatusRender` used to call
 * `renderStatusInto`, which removed *every* child of `#status` and rebuilt
 * the whole subtree — on each of the 60+ redraws a single trace open
 * triggers.  `.location-path`, `#copy-path-image`, `#file-info-status` and
 * both auto-hide hosts were therefore destroyed and re-created dozens of
 * times per second while the app was still loading, and each pass also
 * emitted an ERROR-level log line.
 *
 * The failure that motivated this is worth recording, together with what
 * later turned out to be wrong about it.  When `readyOnEntryTest` timed out
 * waiting for `.location-path`, the captured DOM showed the element present,
 * in the page Playwright held (the same page whose console the run
 * captured), carrying the correct `path:line#ticks` text — and Playwright's
 * call log contained no `locator resolved to …` line at all.  That was read
 * as "the locator poll never ran, starved by hundreds of status rebuilds and
 * 700+ `console.error` round-trips in a few seconds".
 *
 * **That reading is withdrawn.**  A call log holding nothing but
 * `waiting for locator(...)` is simply what Playwright writes for a selector
 * matching zero elements: the injected predicate in
 * `server/frames.js::Frame.waitForSelector` sets its `log` field only when it
 * finds something, and the caller guards with `if (log)`.  So it is the
 * normal shape of a timeout on an element that was not there, not evidence
 * about whether the poll ran — and `DEBUG=pw:protocol` on a reproduced
 * failure shows the poll issuing and answering iterations throughout.  The
 * readiness timeout is a slow launch overrunning its budget; see
 * `lib/fixtures.ts::readyOnEntryTest` and Value-Origin-Tracking M46 for the
 * measurement and for the part of the old evidence that is still unexplained.
 *
 * The churn fix stands on its own merits either way, and this file is its
 * evidence.  Rebuilding the whole `#status` subtree on each of 60+ redraws,
 * each with an ERROR-level log line, is work the renderer should not be doing
 * while the app is still loading — and renderer time during the open is
 * exactly what the readiness budget is spent on.  The shell is now patched in
 * place unless its *structure* changes, the redraws are coalesced to one pass
 * per task turn, and the per-render ERROR log is gone.
 *
 * **M47.**  The strip's tabs are direct children of
 * `#auto-hide-bottom-strip`.  This file is the runnable evidence for that
 * shape; the eight specs that assert against the strip use the same
 * selectors through `page-objects/auto-hide-strip.ts`.
 *
 * **M48.**  `datatable.nim:306` logged
 * `Cannot read properties of null (reading 'scroller')` four times on every
 * launch.
 *
 * **Readiness, and why this file does not use `readyOnEntryTest`.**  Since
 * `d83de2484` the status-bar designer hides `.location-path` and
 * `#copy-path-image` on purpose ("HIDDEN FOR NOW" in `status_bar.styl`,
 * `docs/UI-Design-Decisions.md` D-05), and on 2026-11-11 the decision was to
 * keep them hidden.  The shared fixture now waits for the editor's execution
 * line instead.  This file is about the STATUS BAR's render churn, so it
 * waits on the bar itself: the hidden element is still rendered, still
 * carries the `path:line#ticks` text, and is still patched or rebuilt like
 * every other node of the shell.  `readyOnEntryWithHiddenPath` reads the two
 * facts this file needs directly: the entry location reached the bar
 * (`.location-path` attached with non-empty text — it is rendered only once
 * `locationText` is non-empty) and the bar is laid out (the test-certificate
 * readout, the bar's visible right-hand readout under the current design, has
 * a box).  The node-identity case tags that readout too, so in-place patching
 * is proven on a node the user actually sees.
 *
 * No mocks: a real JavaScript recording opened by the real Electron app.
 */
import { test, expect, READY_ON_ENTRY_BUDGET_MS } from "../../lib/fixtures";
import { recordJsTraceFixture } from "../../lib/js-trace-fixture";
import {
  BOTTOM_STRIP_IN_FOOTER_SELECTOR,
  BOTTOM_STRIP_SELECTOR,
  DEFAULT_BOTTOM_TAB_COUNT,
  DEFAULT_BOTTOM_TAB_TITLES,
  RETIRED_BOTTOM_TABS_SELECTOR,
  bottomStripTab,
  bottomStripTabs,
  waitForDefaultBottomTabs,
} from "../../page-objects/auto-hide-strip";

/**
 * Two statements on line 1 and one on line 2, so a single step-over moves
 * the status bar's location text without changing anything structural.
 */
const PROGRAM = "var a = 1; var b = 2;\nvar c = a + b;\n";

const fixture = recordJsTraceFixture("status-render-stability", PROGRAM);

test.use({ sourcePath: fixture.traceDir, launchMode: "trace-folder" });

/**
 * Upper bound on the number of *render passes* a trace open may cost.
 *
 * The requests themselves are not bounded here — they come from six
 * independent and individually legitimate sources (see the comment above
 * `requestStatusRender` in `src/frontend/ui/status.nim`) and a future
 * feature is allowed to add a seventh.  What must stay bounded is the work:
 * one coalesced pass per task turn, and a *rebuild* only when the bar's
 * structure actually changes.
 *
 * The structural transitions on a clean open are: empty shell → shell with
 * a location, plus the connection/finished toggles the session may pass
 * through.  Eight leaves room for those without leaving room for the old
 * "rebuild on every redraw" behaviour, which produced 60+.
 */
const MAX_SHELL_REBUILDS = 8;

/** The test-certificate readout: always rendered, and visible under the
 * current design (with the path hidden it is the bar's last readout). */
const CERTIFICATE_READOUT = "#status-base .test-certificate-status";

/**
 * The launch reached its entry location and the footer is laid out, read
 * without requiring `.location-path` to be painted (see the file header).
 *
 * Not `state: "attached"` alone, which `readyOnEntryTest`'s comment rightly
 * warns against: the element exists before the bar has a box.  The visible
 * certificate readout in the same `#status-base` is what says the bar has one.
 */
async function readyOnEntryWithHiddenPath(
  page: import("@playwright/test").Page,
): Promise<void> {
  const path = page.locator(".location-path");
  await path.waitFor({ state: "attached", timeout: READY_ON_ENTRY_BUDGET_MS });
  await expect
    .poll(async () => ((await path.textContent()) ?? "").trim(), {
      timeout: READY_ON_ENTRY_BUDGET_MS,
    })
    .not.toBe("");
  await page
    .locator(CERTIFICATE_READOUT)
    .waitFor({ state: "visible", timeout: READY_ON_ENTRY_BUDGET_MS });
}

interface StatusRenderStats {
  requests: number;
  passes: number;
  rebuilds: number;
}

async function statusRenderStats(
  page: import("@playwright/test").Page,
): Promise<StatusRenderStats> {
  return page.evaluate(() => {
    const read = (window as unknown as {
      __ctStatusRenderStats?: () => StatusRenderStats;
    }).__ctStatusRenderStats;
    if (!read) {
      throw new Error(
        "window.__ctStatusRenderStats is missing — the renderer's status " +
          "bookkeeping (src/frontend/ui/status.nim) did not load",
      );
    }
    return read();
  }) as Promise<StatusRenderStats>;
}

test.describe("status bar render stability", () => {
  test.setTimeout(180_000);

  test("verify_status_bar_nodes_survive_a_redraw", async ({ ctPage }) => {
    await readyOnEntryWithHiddenPath(ctPage);

    // Tag the nodes whose identity the milestone cares about.  A tag set
    // from the page survives only as long as the element object does: if
    // the status bar rebuilds its subtree, the tagged nodes are discarded
    // and the freshly created replacements carry no tag.
    const tagged = await ctPage.evaluate(() => {
      const ids = [
        ".location-path",
        "#copy-path-image",
        "#file-info-status",
        "#auto-hide-bottom-strip",
        "#auto-hide-collapsed-icon-zone",
        // The visible right-hand readout under the current design (literal:
        // this list is also evaluated inside the page).
        "#status-base .test-certificate-status",
      ];
      const missing: string[] = [];
      for (const selector of ids) {
        const el = document.querySelector(selector);
        if (!el) {
          missing.push(selector);
          continue;
        }
        el.setAttribute("data-ct-identity-probe", selector);
      }
      return { missing };
    });
    expect(
      tagged.missing,
      "every status-bar node under test must exist before the step",
    ).toEqual([]);

    const locationBefore = await ctPage
      .locator(".location-path")
      .textContent();
    expect(locationBefore ?? "").not.toBe("");

    // Step, which changes `StatusBaseModel.locationText` (the text is
    // `path:line#rrTicks`, so even a same-line hop moves it) and therefore
    // forces the status bar to redraw with new content.  Driven through the
    // same statement-granularity surface the statement step-over scenario
    // (`src/tests/scenarios/debug-controls/statement-step-over-one-statement.yaml`)
    // uses, and asserted to exist rather than optional-chained away, so a
    // missing wiring fails here instead of silently making this test a
    // no-op.
    await ctPage.evaluate(() => {
      const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
      const fn = w?.data?.services?.debugger?.stepOverStatement;
      if (typeof fn !== "function") {
        throw new Error(
          "data.services.debugger.stepOverStatement is not a function; " +
            "cannot drive a step to redraw the status bar",
        );
      }
      fn.call(w.data.services.debugger);
    });

    await expect
      .poll(async () => ctPage.locator(".location-path").textContent(), {
        timeout: 30_000,
        intervals: [100, 250, 500],
      })
      .not.toBe(locationBefore);

    // The text moved; the elements did not.
    const survivors = await ctPage.evaluate(() =>
      Array.from(document.querySelectorAll("[data-ct-identity-probe]")).map(
        (el) => el.getAttribute("data-ct-identity-probe"),
      ),
    );
    expect(
      survivors.sort(),
      "a location change must patch the status bar, not rebuild it",
    ).toEqual(
      [
        ".location-path",
        "#copy-path-image",
        "#file-info-status",
        "#auto-hide-bottom-strip",
        "#auto-hide-collapsed-icon-zone",
        // The certificate readout, tagged above.
        "#status-base .test-certificate-status",
      ].sort(),
    );
  });

  test("verify_status_render_count_is_bounded_on_trace_open", async ({
    ctPage,
  }) => {
    await readyOnEntryWithHiddenPath(ctPage);

    // Give the startup bursts (`refreshStatusFromDebugger` polls ten times
    // at 500ms, and the replay backend settles the entry location over a
    // second or so) time to finish before reading the counters, so the
    // measurement covers the whole open rather than a prefix of it.
    await ctPage.waitForTimeout(8_000);

    const stats = await statusRenderStats(ctPage);
    console.log(
      `# status renders: requests=${stats.requests} passes=${stats.passes} ` +
        `rebuilds=${stats.rebuilds}`,
    );

    expect(
      stats.requests,
      "the counters must actually be recording something",
    ).toBeGreaterThan(0);

    // Coalescing: a burst of requests inside one task turn must cost one
    // pass.  Opening a trace produced 60+ requests when this was written,
    // so an open that spends a pass per request has lost the coalescing.
    expect(
      stats.passes,
      `render passes (${stats.passes}) must be fewer than requests ` +
        `(${stats.requests}) — redraws are coalesced per task turn`,
    ).toBeLessThan(stats.requests);

    // Reconciliation: passes are cheap only if they patch.  This is the
    // assertion that fails if `renderStatusInto` goes back to tearing the
    // subtree down.
    expect(
      stats.rebuilds,
      `full #status rebuilds (${stats.rebuilds}) must stay at the handful ` +
        "of genuine structural transitions a trace open passes through",
    ).toBeLessThanOrEqual(MAX_SHELL_REBUILDS);
  });

  test("verify_bottom_strip_renders_its_tabs_as_direct_children", async ({
    ctPage,
  }) => {
    await readyOnEntryWithHiddenPath(ctPage);

    // The strip is in the footer, per Auto-Hide-Panes.md §3.1.
    await expect(
      ctPage.locator(BOTTOM_STRIP_IN_FOOTER_SELECTOR),
    ).toHaveCount(1);

    // The standalone panes `layout.nim` registers at boot are the strip's
    // baseline on every trace open, whatever the recorded language.
    await waitForDefaultBottomTabs(ctPage);
    for (const title of DEFAULT_BOTTOM_TAB_TITLES) {
      await expect(
        bottomStripTab(ctPage, title),
        `the ${title} pane must appear in the bottom strip`,
      ).toHaveCount(1);
    }

    // Direct children, with nothing wrapping them: `bottomStripTabs` uses
    // the `> .auto-hide-strip-tab` child combinator, so a re-introduced
    // wrapper would make these two counts disagree.
    const descendantTabs = ctPage.locator(
      `${BOTTOM_STRIP_SELECTOR} .auto-hide-strip-tab`,
    );
    await expect(descendantTabs).toHaveCount(DEFAULT_BOTTOM_TAB_COUNT);

    // The retired wrapper class must not be back.
    await expect(ctPage.locator(RETIRED_BOTTOM_TABS_SELECTOR)).toHaveCount(0);

    // The host keeps its semantic class alongside the `has-tabs` marker —
    // the strip mount used to overwrite the class outright, so the host's
    // class depended on whether the status render or the strip mount ran
    // last.
    await expect(ctPage.locator(BOTTOM_STRIP_SELECTOR)).toHaveClass(
      /(^|\s)auto-hide-bottom-strip(\s|$)/,
    );
    await expect(ctPage.locator(BOTTOM_STRIP_SELECTOR)).toHaveClass(
      /(^|\s)has-tabs(\s|$)/,
    );
  });

  test("verify_clean_console_on_trace_open", async ({
    ctPage,
    consoleErrors,
  }) => {
    await readyOnEntryWithHiddenPath(ctPage);
    // Let the panels finish initialising: the DataTable null dereference
    // this guards fired while the event log was still building its tables.
    await ctPage.waitForTimeout(8_000);

    const nullDerefs = consoleErrors.filter((line) =>
      line.includes("Cannot read properties of null"),
    );
    expect(
      nullDerefs,
      "opening a trace must not log a null dereference — see M48; the " +
        "known one was `datatable.nim:306` reading `scroller` off a " +
        "DataTable that had not been constructed yet",
    ).toEqual([]);

    // The status bar used to log one ERROR line per render, 60+ per open.
    const statusRenderLogs = consoleErrors.filter((line) =>
      line.includes("status: rendering status bar"),
    );
    expect(
      statusRenderLogs,
      "the status bar must not log at ERROR on the happy path",
    ).toEqual([]);

    // ------------------------------------------------------------------
    // Assert the whole ERROR bucket, not two known substrings.
    //
    // The two assertions above are M48's, and they could only ever be
    // written as substring filters because a clean trace open used to emit
    // 713 ERROR lines — 705 of them progress traces ("creating store",
    // "mounting now", "mount COMPLETE", "synced N locals") logged through
    // `cerror` across NINE renderer modules, plus three the harness itself
    // emitted at ERROR while reporting a healthy page.  Those have since
    // been demoted to their proper levels, leaving 3.  The bucket can now be
    // asserted whole: an ERROR line that survives here is one that MEANS
    // something.
    //
    // Do not add to ALLOWED_STARTUP_ERRORS to make a red run green.  Each
    // entry is a genuine startup error that is filed and outlives this
    // milestone; the allowlist exists so that those do not mask the next
    // real regression, not so that regressions can be waved through.
    const ALLOWED_STARTUP_ERRORS: { match: string; why: string }[] = [
      {
        // Thrown by monaco-languageclient's `workerFactory.js` when
        // monaco's TypeScript language mode asks for a web worker and no
        // `MonacoEnvironment.getWorker` is configured for the Electron
        // file:// renderer.  A genuine, separately tracked unhandled
        // rejection; it degrades TS language features in the editor and is
        // not caused by anything under test here.  Fixing it means
        // configuring monaco's worker environment, which is not a logging
        // change.
        match: "Unimplemented worker javascript (workerMain.js)",
        why: "monaco language-client worker is unconfigured in the Electron renderer",
      },
      {
        // Emitted by Electron's sandboxed renderer (via the seccomp filter)
        // when the kernel does not handle `prlimit64` from within the sandbox.
        // This is a system-level OS/kernel compatibility warning, not a
        // CodeTracer code defect; it appears consistently on Linux hosts where
        // the seccomp policy blocks that syscall.
        match: "warning: unsupported syscall: __syscall_prlimit64",
        why: "seccomp sandbox blocks prlimit64 on this Linux kernel — OS-level, not a CodeTracer defect",
      },
    ];

    // Restrict to the error-level entries before asserting.  The bucket is
    // normally error-only, but `CODETRACER_TEST_LOG_ALL_CONSOLE=1` — the
    // switch someone debugging a failure here would reach for first — also
    // pushes `[console.log]` / `[console.debug]` lines into it, and without
    // this filter that switch would drown the assertion in ~3000 lines of
    // the very progress traces that were demoted to debug level.
    // `[console.error]` and `[pageerror]` are the two prefixes that
    // `attachErrorCollectors` uses for genuine faults, so this is exactly
    // the ERROR bucket and nothing less.
    const errorLevel = consoleErrors.filter(
      (line) =>
        line.startsWith("[console.error]") || line.startsWith("[pageerror]"),
    );
    const unexplained = errorLevel.filter(
      (line) => !ALLOWED_STARTUP_ERRORS.some((a) => line.includes(a.match)),
    );
    expect(
      unexplained,
      "opening a trace must produce an EMPTY renderer ERROR bucket apart " +
        "from the explicitly justified entries in ALLOWED_STARTUP_ERRORS. " +
        "An ERROR line here is either a real fault worth " +
        "fixing, or a progress trace that belongs at `cdebug` — decide " +
        "which and do that, rather than widening the allowlist.\n" +
        `allowlist: ${ALLOWED_STARTUP_ERRORS.map((a) => `${a.match} (${a.why})`).join("; ")}`,
    ).toEqual([]);
  });
});
