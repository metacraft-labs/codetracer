/**
 * Saving a file in the editor applies it to the running program.
 *
 * With `"applyOnSave": true` in the `hcr` block of `.vscode/launch.json`, and
 * a live-edit session CodeTracer launched, Ctrl+S runs the project's
 * apply-edit command with `--edit-file <path>`.
 *
 * The project's three programs are shell scripts written by this spec, so it
 * needs no demo project: a coordinator that opens its session, a target that
 * waits, and an apply-edit command that records each call. The recorded calls
 * are the witness for what CodeTracer ran; the window's text is the witness
 * for what the user is told.
 *
 * `src/frontend/tests/hcr_apply_on_save_test.nim` covers the cases with no
 * window of their own: a file outside the folder, a save dropped with its
 * session, and the report files.
 *
 * CI runs this in the `test-ui-tests` job, on its Linux leg.
 */
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { test, expect } from "../../lib/fixtures";

const COORDINATOR = `#!/bin/sh
while [ $# -gt 0 ]; do
  case $1 in --socket) socket=$2; shift;; --session-dir) dir=$2; shift;; esac
  shift
done
: > "$socket"; sleep 0.2; : > "$dir/ready"
while [ ! -e "$dir/stop" ] && kill -0 $PPID 2>/dev/null; do sleep 0.1; done
rm -f "$socket"
`;
/** Ends with the session, or after a while. */
const TARGET = `#!/bin/sh
stop=$(dirname "$0")/../session/stop; n=0
while [ ! -e "$stop" ] && [ $n -lt 2800 ]; do sleep 0.1; n=$((n + 1)); done
`;
/**
 * Records `<flag>|<value>|<first line of the file>`, and OVERLAP when two run at once. Waits while
 * `hold` exists. A typed edit also waits while `hold-typed` exists.
 */
const COMMAND = `#!/bin/sh
here=$(dirname "$0")
mkdir "$here/busy" 2>/dev/null || echo OVERLAP >> "$here/calls"
while [ $# -gt 0 ]; do
  case $1 in
    --edit|--edit-file) flag=$1; value=$2;;
    --json-out) report=$2;;
  esac
  shift 2
done
text=
if [ "$flag" = --edit-file ]; then text=$(head -n 1 "$value"); fi
sleep 0.3
while [ -e "$here/hold" ] || { [ "$flag" = --edit ] && [ -e "$here/hold-typed" ]; }; do
  sleep 0.05
done
status=applied
case $text in *refuse*) status=edit-needs-constant;; *same*) status=nothing-to-reload;; esac
echo "$flag|$value|$text" >> "$here/calls"
printf '{"status":"%s","surfaceRow":"","message":"from the command","remedy":""}' "$status" > "$report"
rmdir "$here/busy"
`;

interface Project {
  root: string;
  source: string;
  calls: () => string[];
  /** Keeps the command from ending until the returned function is called. */
  hold: (name?: "hold" | "hold-typed") => () => void;
  /** Whether a command is running. */
  busy: () => boolean;
}

function makeProject(applyOnSave: boolean): Project {
  const root = fs.realpathSync(
    fs.mkdtempSync(path.join(os.tmpdir(), "ct-apply-on-save-gui-")),
  );
  const folder = path.join(root, "proj");
  const bin = path.join(root, "bin");
  fs.mkdirSync(path.join(folder, ".vscode"), { recursive: true });
  fs.mkdirSync(bin);
  const script = (name: string, body: string): string => {
    const file = path.join(bin, name);
    fs.writeFileSync(file, body, { mode: 0o755 });
    return file;
  };
  const hcr: Record<string, unknown> = {
    coordinator: script("coordinator.sh", COORDINATOR),
    targetSymbol: "f",
    applyEditCommand: script("command.sh", COMMAND),
    sessionDir: path.join(root, "session"),
  };
  if (applyOnSave) hcr.applyOnSave = true;
  const configuration = {
    name: "fire",
    type: "x",
    request: "launch",
    program: script("target.sh", TARGET),
    hcr,
  };
  fs.writeFileSync(
    path.join(folder, ".vscode", "launch.json"),
    JSON.stringify({ version: "0.2.0", configurations: [configuration] }),
  );
  const source = path.join(folder, "fire.cpp");
  fs.writeFileSync(source, "// start\nint fire() { return 1; }\n");
  return {
    root,
    source,
    calls: () => {
      const file = path.join(bin, "calls");
      if (!fs.existsSync(file)) return [];
      return fs.readFileSync(file, "utf8").split("\n").filter(Boolean);
    },
    hold: (name = "hold") => {
      const file = path.join(bin, name);
      fs.writeFileSync(file, "");
      return () => fs.rmSync(file);
    },
    busy: () => fs.existsSync(path.join(bin, "busy")),
  };
}

/** Replaces the file's first line in the editor and saves with Ctrl+S. */
async function editAndSave(page: any, text: string): Promise<void> {
  await page.locator(".monaco-editor .view-line").first().click();
  await page.keyboard.press("Control+Home");
  await page.keyboard.press("Shift+End");
  await page.keyboard.type(`// ${text}`);
  await page.keyboard.press("Control+S");
}

async function savedAs(project: Project, text: string): Promise<void> {
  await expect
    .poll(() => fs.readFileSync(project.source, "utf8").split("\n")[0], {
      timeout: 30_000,
    })
    .toBe(`// ${text}`);
}

/** Runs a command from the command palette. */
async function runCommand(page: any, query: string, name: string): Promise<void> {
  await page.keyboard.press("Control+KeyP");
  const box = page.locator("#command-query-text");
  await expect(box).toBeVisible({ timeout: 30_000 });
  await box.fill(query);
  await page
    .locator(".command-results .command-result.command-command")
    .filter({ hasText: name })
    .first()
    .click();
}

async function launchSession(page: any): Promise<void> {
  await runCommand(page, ":Launch Under", "Launch Under Live Edit (HCR)…");
  await expect(page.locator("[data-hcr-live-edit-status]")).toHaveText(
    "session-ready",
    { timeout: 60_000 },
  );
}

async function openedEditor(page: any): Promise<void> {
  await expect(page.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(".monaco-editor .view-line").first()).toContainText(
    "start",
    { timeout: 60_000 },
  );
}

/** Ends the coordinator and the target this project's session started. */
function endSession(project: Project): void {
  const session = path.join(project.root, "session");
  if (fs.existsSync(session)) fs.writeFileSync(path.join(session, "stop"), "");
}

/** Time enough for a call that must not come: the command itself takes 0.3 s. */
const QUIET_MS = 3_000;

test.skip(process.platform !== "linux", "the stand-in programs open a Linux session");

test.describe("a project that applies on save", () => {
  const project = makeProject(true);
  test.use({ launchMode: "edit", editFolderPath: project.source });
  test.setTimeout(240_000);
  test.afterAll(() => {
    endSession(project);
    fs.rmSync(project.root, { recursive: true, force: true });
  });

  test("a saved file is applied to the running program", async ({ ctPage }) => {
    await openedEditor(ctPage);
    const status = ctPage.locator("[data-hcr-live-edit-status]");
    const call = (text: string) => `--edit-file|${project.source}|// ${text}`;

    // Before a session, a save is only a save.
    await editAndSave(ctPage, "before");
    await savedAs(project, "before");
    await ctPage.waitForTimeout(QUIET_MS);
    expect(project.calls()).toEqual([]);

    await launchSession(ctPage);
    const expected = [call("one")];
    await editAndSave(ctPage, "one");
    await expect.poll(project.calls, { timeout: 30_000 }).toEqual(expected);
    await expect(status).toHaveText("applied", { timeout: 15_000 });

    // Three saves within one run: the first runs, only the last follows it.
    const release = project.hold();
    await editAndSave(ctPage, "two");
    await expect.poll(project.busy, { timeout: 30_000 }).toBe(true);
    // The panel no longer shows the first save's answer.
    await expect(status).toHaveText("applying…");
    await expect(ctPage.locator("[data-hcr-live-edit-detail]")).toHaveText(project.source);
    // A panel that is opened during the run shows it too.
    await ctPage.locator(".hcr-live-edit-close").click();
    await expect(status).toHaveCount(0);
    await runCommand(ctPage, ":Live Edit", "Live Edit (HCR)…");
    await expect(status).toHaveText("applying…");
    for (const text of ["three", "four"]) {
      await editAndSave(ctPage, text);
      await savedAs(project, text);
    }
    release();
    await expect
      .poll(() => project.calls().at(-1), { timeout: 30_000 })
      .toBe(call("four"));
    await ctPage.waitForTimeout(QUIET_MS);
    expect(project.calls()).toEqual([call("one"), call("two"), call("four")]);
    const before = project.calls().length;

    // A refusal is shown, and the file stays saved.
    await editAndSave(ctPage, "refuse");
    await expect(status).toHaveText("edit-needs-constant", { timeout: 30_000 });
    await savedAs(project, "refuse");

    // Nothing to reload is said without the word "refused".
    await editAndSave(ctPage, "same");
    await expect(status).toHaveText("nothing-to-reload", { timeout: 30_000 });
    const notice = ctPage.getByText("nothing to reload — from the command");
    await expect(notice.first()).toBeVisible({ timeout: 15_000 });
    await expect(notice.first()).not.toContainText("refused");

    // The panel's typed edit still works.
    const input = ctPage.locator("[data-hcr-live-edit-input]");
    await input.fill("rise_speed=2");
    await input.press("Enter");
    await expect(status).toHaveText("applied", { timeout: 30_000 });
    expect(project.calls().slice(before)).toEqual([
      call("refuse"),
      call("same"),
      "--edit|rise_speed=2|",
    ]);
  });
});

test.describe("a project that does not ask for it", () => {
  const project = makeProject(false);
  test.use({ launchMode: "edit", editFolderPath: project.source });
  test.setTimeout(240_000);
  test.afterAll(() => {
    endSession(project);
    fs.rmSync(project.root, { recursive: true, force: true });
  });

  test("a saved file is only saved", async ({ ctPage }) => {
    await openedEditor(ctPage);
    await launchSession(ctPage);
    await editAndSave(ctPage, "saved");
    await savedAs(project, "saved");
    await ctPage.waitForTimeout(QUIET_MS);
    expect(project.calls()).toEqual([]);
  });
});

/** The panel while a command runs. Each case starts the app and the project afresh. */
test.describe("while a saved file is being applied", () => {
  const status = (page: any) => page.locator("[data-hcr-live-edit-status]");
  const detail = (page: any) => page.locator("[data-hcr-live-edit-detail]");
  const project = makeProject(true);
  const call = (text: string) => `--edit-file|${project.source}|// ${text}`;
  test.use({ launchMode: "edit", editFolderPath: project.source });
  test.setTimeout(120_000);
  test.beforeEach(() => {
    // What the case before left behind would hold up this one.
    for (const name of ["session", "bin/calls", "bin/busy", "bin/hold", "bin/hold-typed"]) {
      fs.rmSync(path.join(project.root, name), { recursive: true, force: true });
    }
    fs.writeFileSync(project.source, "// start\nint fire() { return 1; }\n");
  });
  test.afterEach(() => endSession(project));
  test.afterAll(() => fs.rmSync(project.root, { recursive: true, force: true }));

  /** Saves `text` and returns once its command runs. The command ends when the result is called. */
  async function applying(page: any, text: string): Promise<() => void> {
    await openedEditor(page);
    await launchSession(page);
    const release = project.hold();
    await editAndSave(page, text);
    await expect.poll(project.busy, { timeout: 30_000 }).toBe(true);
    await expect(status(page)).toHaveText("applying…");
    await expect(detail(page)).toHaveText(project.source);
    return release;
  }

  test("a typed edit waits for its turn", async ({ ctPage }) => {
    const release = await applying(ctPage, "refuse");
    const releaseTyped = project.hold("hold-typed");
    const input = ctPage.locator("[data-hcr-live-edit-input]");
    // Set without an input event: typing also applies the edit after a short pause, and on a
    // slow machine that would come on top of Enter.
    await input.evaluate((field: any) => { field.value = "rise_speed=3"; });
    await input.press("Enter");
    await expect(detail(ctPage)).toHaveText("rise_speed=3");
    await expect(status(ctPage)).toHaveText("applying…");
    await ctPage.waitForTimeout(QUIET_MS);
    expect(project.calls()).toEqual([]);
    // A panel that is opened now shows the edit that is running.
    await ctPage.locator(".hcr-live-edit-close").click();
    await runCommand(ctPage, ":Live Edit", "Live Edit (HCR)…");
    await expect(detail(ctPage)).toHaveText(project.source);

    // The save's answer does not stand for the typed edit's.
    release();
    await expect(ctPage.getByText("refused: edit-needs-constant").first()).toBeVisible({
      timeout: 30_000,
    });
    await expect(detail(ctPage)).toHaveText("rise_speed=3");
    await expect(status(ctPage)).toHaveText("applying…");
    expect(project.calls()).toEqual([call("refuse")]);
    releaseTyped();
    await expect(status(ctPage)).toHaveText("applied", { timeout: 30_000 });
    expect(project.calls()).toEqual([call("refuse"), "--edit|rise_speed=3|"]);
  });

  test("the panel follows it in another tab", async ({ ctPage }) => {
    const release = await applying(ctPage, "tab");
    const notice = ctPage.getByText("applied — from the command");
    await ctPage.locator(".session-tab-add").click();
    await expect(ctPage.locator(".session-tab")).toHaveCount(2);
    await expect(ctPage.locator(".session-tab").nth(1)).toHaveClass(/active/);
    await expect(status(ctPage)).toHaveText("applying…");
    await expect(detail(ctPage)).toHaveText(project.source);
    release();
    await expect(status(ctPage)).toHaveText("applied", { timeout: 30_000 });
    // The notification is for the tab that saved. It comes after the panel's news.
    await ctPage.waitForTimeout(1_000);
    await expect(notice).toHaveCount(0);
    await ctPage.locator(".session-tab").nth(0).click();
    await expect(notice.first()).toBeVisible({ timeout: 15_000 });
    await expect(status(ctPage)).toHaveText("applied");
  });

  test("a page that loads again shows it", async ({ ctPage }) => {
    const release = await applying(ctPage, "reload");
    await ctPage.reload();
    await expect(ctPage.locator(".monaco-editor .view-line").first()).toContainText(
      "reload",
      { timeout: 60_000 },
    );
    await expect(status(ctPage)).toHaveCount(0);
    await runCommand(ctPage, ":Live Edit", "Live Edit (HCR)…");
    await expect(detail(ctPage)).toHaveText(project.source);
    await expect(status(ctPage)).toHaveText("applying…");
    release();
    await expect(status(ctPage)).toHaveText("applied", { timeout: 30_000 });
    expect(project.calls()).toEqual([call("reload")]);
  });
});
