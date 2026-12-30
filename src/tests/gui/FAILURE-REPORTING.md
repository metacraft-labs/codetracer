# Test Failure Reporting Conventions

This document describes how to write Playwright tests so that failure messages
immediately identify **which component or feature** failed, without reading the
full stack trace.

## The `component()` helper

`lib/component-labels.ts` exports `component(name)`. It returns a handle with
two methods:

- **`label(description)`** — returns a string `"[NAME] description"` to pass
  as the second argument to `expect()`.  Playwright prepends it to every
  assertion failure.
- **`step(test, description, fn)`** — wraps `fn` in a named `test.step()`.
  The step title appears in the HTML report on failure.

```typescript
import { component } from "../lib/component-labels";
import { test, expect } from "../lib/fixtures";

const ct = component("CALLTRACE");

test("pane attaches after entry", async ({ ctPage }) => {
  const pane = ctPage.locator("div[id^='calltraceComponent']").first();
  await expect(pane, ct.label("pane attached")).toBeAttached({ timeout: 15_000 });
});
```

Failure before:

```text
Error: Timed out waiting for expect(received).toBeAttached()
Expected: attached
```

Failure after:

```text
Error: [CALLTRACE] pane attached
Expected: attached
```

## Naming convention for `test.describe()` and `test()`

Use `feature-area/specific-behavior` as a mental model, even when the describe
block name matches the directory. Keep names short and predictable:

```typescript
test.describe("CALLTRACE", () => {
  test("pane is present in default layout", ...);
  test("shows entries after step-in", ...);
  test("tab switch does not crash pane", ...);
});
```

The describe block name appears in the HTML report header, so "CALLTRACE" or
"EVENT-LOG" (the component area) surfaces the failure context immediately.

## When to use `test.step()`

Wrap multi-action sequences that belong to one logical assertion:

```typescript
await ct.step(test, "step into and verify entry count increases", async () => {
  const before = await lines.count();
  await layout.clickStepInButton();
  await ctPage.waitForTimeout(1_500);
  expect(await lines.count()).toBeGreaterThanOrEqual(before);
});
```

For single-assertion tests, `component.label()` on the `expect()` call is
enough; `test.step()` is most useful when the report would otherwise show a
bare locator timeout with no context.

## Component name constants

Use these names consistently across the test suite:

| Pane             | Name constant      |
|------------------|--------------------|
| Call Trace       | `"CALLTRACE"`      |
| Event Log        | `"EVENT-LOG"`      |
| Debug Controls   | `"DEBUG-CONTROLS"` |
| Scratchpad       | `"SCRATCHPAD"`     |
| Variables        | `"VARIABLES"`      |
| Editor           | `"EDITOR"`         |
| Status Bar       | `"STATUS-BAR"`     |
