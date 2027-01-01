/**
 * navigation-guard.spec.ts — a page of the desktop app never leaves its
 * window, and nothing it links to opens without the user's yes.
 *
 * `src/frontend/index/navigation_guard.nim` holds that for every window. These
 * tests click and call the ways out a page has, on the real app with its real
 * window settings and its real editors:
 *
 *   - with Monaco as the editor: a link in a hover, whose text comes from a
 *     language server, and one in the source text itself;
 *   - `window.open`, `target="_blank"`, a plain link and `location`;
 *   - a frame, a `<webview>`, a form, a dropped file, a server's redirect;
 *   - a hyperlink in a terminal's output.
 *
 * STAND-INS, and why. `dialog.showMessageBox` answers as the test says and
 * records what it was asked: the system's dialog cannot be operated from a
 * test. `shell.openExternal` records the address and opens nothing, and
 * `xdg-open`/`xdg-email`, which Chromium itself starts for a scheme it does not
 * know, are scripts that write their arguments to a file: a failing run must
 * not open programs on the machine it runs on. So is `codex-acp`, the agent the
 * Agent Activity pane starts: no test here talks to one. The only server is one this file
 * starts on 127.0.0.1; it counts its visitors.
 */

import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import type { AddressInfo } from "node:net";

import type { ElectronApplication, Page } from "@playwright/test";

import { test, expect } from "../../lib/fixtures";

const isLinux = process.platform === "linux";

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "ct-nav-guard-"));
const sourceFile = path.join(scratch, "hello.c");
/** An address in the source text itself, which Monaco makes a link of. */
const SOURCE_LINK = "https://source.example.invalid/notes";
fs.writeFileSync(
  sourceFile,
  `\n\n\n\n\n// See ${SOURCE_LINK} for more.\n\nint main() { return 0; }\n`,
);
const otherPage = path.join(scratch, "other.html");
fs.writeFileSync(otherPage, "<!doctype html><title>other page</title>other page\n");

/** Programs Chromium would start, replaced by ones that only write down what they were given. */
const openersDir = path.join(scratch, "openers");
const openersLog = path.join(scratch, "openers.log");
fs.mkdirSync(openersDir);
for (const name of ["xdg-open", "xdg-email", "codex-acp"]) {
  fs.writeFileSync(
    path.join(openersDir, name),
    `#!/bin/sh\necho "${name} $*" >> "${openersLog}"\n`,
    { mode: 0o755 },
  );
}

const withoutPrograms: Record<string, string> = isLinux
  ? { PATH: `${openersDir}${path.delimiter}${process.env.PATH ?? ""}` }
  : {};

/** What came of one way out of the page. */
interface Outcome {
  /** The addresses the user was asked about, as the question showed them. */
  asked: string[];
  /** The addresses handed to the system's browser. */
  opened: string[];
  /** Windows that appeared: their address, and whether their page has Node. */
  newWindows: string[];
  /** The page left the application. */
  leftApp: boolean;
  /** Programs started by Chromium itself. */
  programs: string[];
}

const NOTHING: Outcome = { asked: [], opened: [], newWindows: [], leftApp: false, programs: [] };

const OPEN = 0;
const CANCEL = 1;

async function standInForDialogs(app: ElectronApplication): Promise<void> {
  await app.evaluate(({ dialog, shell }) => {
    const seen = { asked: [] as string[], questions: [] as any[], opened: [] as string[], answer: 1, hold: false };
    (globalThis as any).__navigationGuardTest = seen;
    (dialog as any).showMessageBox = async (...args: any[]) => {
      const options = args[args.length - 1];
      seen.questions.push({ ...options, hasWindow: args.length === 2 });
      seen.asked.push(String(options.detail).split("\n\n").pop()!.replaceAll("\n", ""));
      while (seen.hold) await new Promise((done) => setTimeout(done, 50));
      return { response: seen.answer, checkboxChecked: false };
    };
    (shell as any).openExternal = async (url: string) => {
      seen.opened.push(url);
    };
  });
}

/** Do `act`, give its effects time to show, and say what they were. */
async function outcomeOf(
  app: ElectronApplication,
  answer: number,
  act: () => Promise<unknown>,
): Promise<Outcome> {
  fs.writeFileSync(openersLog, "");
  const before = await app.evaluate(({ BrowserWindow }, answer) => {
    const seen = (globalThis as any).__navigationGuardTest;
    seen.asked = [];
    seen.questions = [];
    seen.opened = [];
    seen.answer = answer;
    return BrowserWindow.getAllWindows().map((w: any) => ({ id: w.id, url: w.webContents.getURL() }));
  }, answer);
  let failure: unknown = undefined;
  await act().catch((error) => {
    failure = error;
  });
  await new Promise((done) => setTimeout(done, 1_500));
  const after = await app.evaluate(async ({ BrowserWindow }, before) => {
    const seen = (globalThis as any).__navigationGuardTest;
    const newWindows: string[] = [];
    let leftApp = false;
    for (const w of BrowserWindow.getAllWindows()) {
      const known = before.find((b: any) => b.id === w.id);
      const url = w.webContents.getURL();
      if (known) {
        const plain = (u: string) => u.split("#")[0];
        if (plain(known.url) !== plain(url)) {
          leftApp = true;
          await w.loadURL(known.url).catch(() => undefined);
        }
        continue;
      }
      const node = await Promise.race([
        w.webContents.executeJavaScript("typeof require !== 'undefined'").catch(() => "?"),
        new Promise((done) => setTimeout(() => done("no page"), 1_000)),
      ]);
      newWindows.push(`${url} node=${String(node)}`);
      w.destroy();
    }
    return { asked: seen.asked, opened: seen.opened, newWindows, leftApp };
  }, before);
  // A page that left under the call explains the call's failure; anything else
  // means the way out was never tried, which must not read as "refused".
  if (failure !== undefined && !after.leftApp) throw failure;
  const programs = fs.readFileSync(openersLog, "utf8").split("\n")
    .filter((line) => line.startsWith("xdg-"));
  return { ...after, programs };
}

/**
 * Click the middle of `selector`'s first match, as a user's hand does. The
 * tool's own `click()` waits for the navigation a link starts, which here never
 * happens, and for an element an editor may redraw under the pointer.
 */
async function clickAt(
  page: Page,
  selector: string,
  how: { button?: "left" | "middle"; key?: "ControlOrMeta" | "Shift" } = {},
): Promise<void> {
  const at = await page.evaluate((selector) => {
    const box = document.querySelector(selector)?.getBoundingClientRect();
    return box ? { x: box.x + box.width / 2, y: box.y + box.height / 2 } : null;
  }, selector);
  if (at === null) throw new Error(`${selector} is not drawn`);
  if (how.key) await page.keyboard.down(how.key);
  try {
    await page.mouse.move(at.x, at.y);
    await page.waitForTimeout(300);
    await page.mouse.click(at.x, at.y, { button: how.button ?? "left" });
  } finally {
    if (how.key) await page.keyboard.up(how.key);
  }
}

/** The page's own ways out, each a function run in the page as if by a click. */
const WAYS: Record<string, (url: string) => void> = {
  "window.open": (url) => void window.open(url),
  "window.open without opener": (url) => void window.open(url, "_blank", "noopener"),
  "a link to a new window": (url) => {
    const a = document.createElement("a");
    a.href = url;
    a.target = "_blank";
    document.body.append(a);
    a.click();
    a.remove();
  },
  "a plain link": (url) => {
    const a = document.createElement("a");
    a.href = url;
    document.body.append(a);
    a.click();
    a.remove();
  },
  location: (url) => {
    window.location.href = url;
  },
  "location.replace": (url) => window.location.replace(url),
};

test.describe("a page of the desktop app", () => {
  test.use({
    launchMode: "edit",
    editFolderPath: sourceFile,
    launchEnv: withoutPrograms,
  });
  test.setTimeout(300_000);

  let server: http.Server;
  let site = "";
  let visits: string[] = [];

  test.beforeAll(async () => {
    server = http.createServer((request, response) => {
      visits.push(request.url ?? "");
      if (request.url === "/redirects") {
        response.writeHead(302, { location: "/arrived" });
        response.end();
        return;
      }
      response.setHeader("content-type", "text/html");
      response.end("<!doctype html><title>a site</title>a site\n");
    });
    await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
    site = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  });

  test.afterAll(async () => {
    await new Promise((done) => server.close(done));
  });

  /** The app, ready, with the stand-ins in place. */
  async function ready(page: Page, app: ElectronApplication | null): Promise<ElectronApplication> {
    if (app === null) throw new Error("this spec needs the Electron app");
    await page.waitForSelector(".monaco-editor .view-line", { timeout: 120_000 });
    await standInForDialogs(app);
    visits = [];
    // Positive control: this is the desktop window, with its own settings.
    expect(await page.evaluate(() => typeof (globalThis as any).require)).toBe("function");
    return app;
  }

  /** Open the source file from the tree, so that its editor is on screen. */
  async function openSource(page: Page): Promise<void> {
    const name = path.basename(sourceFile);
    await page.locator(".isonim-filesystem, .filesystem").getByText(name, { exact: true }).first().click();
    const line = page.locator(".monaco-editor .view-line", { hasText: "main" });
    await expect
      .poll(async () => {
        const height = await page.evaluate(() => window.innerHeight);
        const boxes = await Promise.all((await line.all()).map((l) => l.boundingBox()));
        return boxes.some((b) => b !== null && b.y > 0 && b.y + b.height < height);
      }, { message: "the source is on screen", timeout: 30_000 })
      .toBe(true);
  }

  /** Show a hover whose text holds a link to `url`, and click the link. */
  async function clickHoverLink(page: Page, url: string): Promise<void> {
    await showHover(page, url);
    const link = page.locator(".monaco-hover a", { hasText: "the documentation" }).first();
    // Positive control: Monaco rendered the address as a link.
    await expect(link).toHaveAttribute("data-href", url, { timeout: 20_000 });
    await expect(link).toBeVisible({ timeout: 20_000 });
    // By position: `link.click()` waits for the navigation it starts, and the
    // guard's whole point is that this one never happens.
    const box = await link.boundingBox();
    if (box === null) throw new Error("the link is not drawn");
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  }

  /**
   * Rest the pointer on a word whose hover text holds a link to `url`. The text
   * hangs on a decoration, as the app's build messages do; an editor draws it
   * exactly as it does a language server's.
   */
  async function showHover(page: Page, url: string): Promise<void> {
    await page.evaluate((url) => {
      const g = globalThis as any;
      const d = g.data;
      const editor = d.ui.editors[d.services.editor.active].monacoEditor;
      const model = editor.getModel();
      const [match] = model.findMatches("main", false, false, true, null, false);
      g.__guardHover = editor.deltaDecorations(g.__guardHover ?? [], [
        { range: match.range, options: { hoverMessage: { value: `[the documentation](${url})` } } },
      ]);
    }, url);
    await page.mouse.move(5, 5);
    await page.waitForTimeout(400);
    const box = await page.locator(".monaco-editor .view-line", { hasText: "main" }).first()
      .getByText("main").first().boundingBox();
    if (box === null) throw new Error("the source line is not drawn");
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.move(box.x + box.width / 2 + 1, box.y + box.height / 2);
  }

  test("every way out of the page asks for a web or mail address and refuses the rest", async ({
    ctPage,
    electronApp,
  }) => {
    const app = await ready(ctPage, electronApp);
    const targets: Record<string, string> = {
      web: `${site}/page`,
      file: `file://${otherPage}`,
      mail: "mailto:someone@example.invalid",
      "another program": "ct-guard-test:hello",
    };
    const got: Record<string, Outcome> = {};
    const want: Record<string, Outcome> = {};
    for (const [way, leave] of Object.entries(WAYS)) {
      for (const [kind, url] of Object.entries(targets)) {
        got[`${way}: ${kind}`] = await outcomeOf(app, CANCEL, () =>
          ctPage.evaluate(leave as any, url),
        );
        want[`${way}: ${kind}`] = ["web", "mail"].includes(kind) ? { ...NOTHING, asked: [url] } : NOTHING;
      }
    }
    expect(got).toEqual(want);
    // Nothing was fetched on the way to the question.
    expect(visits).toEqual([]);
  });

  test("the question shows the whole address and the site, and Cancel is its default", async ({
    ctPage,
    electronApp,
  }) => {
    const app = await ready(ctPage, electronApp);
    const address = "https://trusted.example@other.example.invalid/path?token=1#end";
    await outcomeOf(app, CANCEL, () => ctPage.evaluate((u) => void window.open(u), address));
    const [question] = await app.evaluate(
      () => (globalThis as any).__navigationGuardTest.questions,
    );
    expect(question).toMatchObject({
      hasWindow: true,
      // Whole, though broken into lines.
      detail: `Site: other.example.invalid\n\n${address}`,
      buttons: ["Open", "Cancel"],
      defaultId: CANCEL,
      cancelId: CANCEL,
    });
  });

  test("a page that asks again and again gets one question", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const outcome = await outcomeOf(app, CANCEL, async () => {
      await app.evaluate(() => void ((globalThis as any).__navigationGuardTest.hold = true));
      await ctPage.evaluate((site) => {
        for (let i = 0; i < 5; i++) window.open(`${site}/${i}`);
      }, site);
      await ctPage.waitForTimeout(500);
      await app.evaluate(() => void ((globalThis as any).__navigationGuardTest.hold = false));
    });
    expect(outcome).toEqual({ ...NOTHING, asked: [`${site}/0`] });
  });

  test("frames, webviews, dropped files and forms lead nowhere", async ({
    ctPage,
    electronApp,
  }) => {
    const app = await ready(ctPage, electronApp);
    const got: Record<string, Outcome> = {};
    got["a frame"] = await outcomeOf(app, OPEN, () =>
      ctPage.evaluate((url) => {
        const frame = document.createElement("iframe");
        frame.src = url;
        document.body.append(frame);
      }, `${site}/frame`),
    );
    got["a frame with a file"] = await outcomeOf(app, OPEN, () =>
      ctPage.evaluate((url) => {
        const frame = document.createElement("iframe");
        frame.src = url;
        document.body.append(frame);
      }, `file://${otherPage}`),
    );
    const framed = ctPage.frames().map((frame) => frame.url());
    got["a webview"] = await outcomeOf(app, OPEN, () =>
      ctPage.evaluate((url) => {
        const view = document.createElement("webview");
        view.setAttribute("src", url);
        document.body.append(view);
      }, `${site}/webview`),
    );
    got["a dropped file"] = await outcomeOf(app, OPEN, async () => {
      const cdp = await ctPage.context().newCDPSession(ctPage);
      const data = { items: [], files: [otherPage], dragOperationsMask: 1 };
      for (const type of ["dragEnter", "dragOver", "drop"] as const) {
        await cdp.send("Input.dispatchDragEvent", { type, x: 400, y: 300, data });
      }
      await cdp.detach();
    });
    got["a form"] = await outcomeOf(app, OPEN, () =>
      ctPage.evaluate(() => {
        const form = document.createElement("form");
        document.body.append(form);
        form.requestSubmit();
      }),
    );
    expect(got).toEqual({
      "a frame": NOTHING,
      "a frame with a file": NOTHING,
      "a webview": NOTHING,
      "a dropped file": NOTHING,
      "a form": NOTHING,
    });
    expect(framed.filter((url) => url.endsWith("/other.html"))).toEqual([]);
    expect(visits).toEqual([]);
  });

  test("a server cannot send a window on to another page", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const url = await app.evaluate(async ({ BrowserWindow }, address) => {
      // Use a fresh partition so the page policy (which blocks unregistered
      // loopback ports) does not prevent the request from reaching the server.
      // The navigation guard registers via app.on("web-contents-created") and
      // applies to every session, so the redirect is still caught.
      const late = new BrowserWindow({ show: false, webPreferences: { partition: "ct-nav-guard-test-isolate" } });
      await late.loadURL(address).catch(() => undefined);
      const reached = late.webContents.getURL();
      late.destroy();
      return reached;
    }, `${site}/redirects`);
    expect(url).not.toContain("/arrived");
    // Positive control: the redirect really was offered.
    expect(visits).toEqual(["/redirects"]);
  });

  test("the page may write to the clipboard and has no other permission", async ({
    ctPage,
    electronApp,
  }) => {
    const app = await ready(ctPage, electronApp);
    const clipboard = () => app.evaluate(({ clipboard }) => clipboard.readText());
    await openSource(ctPage);

    // What the panes' "copy" buttons call.
    await ctPage.evaluate(() => navigator.clipboard.writeText("copied by a button"));
    // The system takes a moment to change the clipboard's owner.
    await expect.poll(clipboard).toBe("copied by a button");
    // Copying and pasting in the editor with the keys.
    await ctPage.locator(".monaco-editor .view-line", { hasText: "main" }).first().click();
    await ctPage.keyboard.press("ControlOrMeta+a");
    await ctPage.keyboard.press("ControlOrMeta+c");
    await expect.poll(clipboard).toContain("int main()");
    await app.evaluate(({ clipboard }) => clipboard.writeText("int pasted;"));
    await expect.poll(clipboard).toBe("int pasted;");
    await ctPage.keyboard.press("ControlOrMeta+v");
    await expect(ctPage.locator(".monaco-editor .view-line", { hasText: "pasted" })).toHaveCount(1);

    // A frame inside the page has not even that permission; the page has.
    expect(await ctPage.evaluate(async () => (await navigator.permissions.query({
      name: "clipboard-write" as any,
    })).state)).toBe("granted");
    const frame = await ctPage.evaluate(async () => {
      const frame = document.createElement("iframe");
      frame.srcdoc = "<!doctype html>";
      const loaded = new Promise((done) => (frame.onload = done));
      document.body.append(frame);
      await loaded;
      const state = await frame.contentWindow!.navigator.permissions.query({
        name: "clipboard-write" as any,
      });
      frame.remove();
      return state.state;
    });
    expect(frame).toBe("denied");

    const states = await ctPage.evaluate(async () => {
      const of = async (what: Promise<unknown>) =>
        what.then(() => "granted", (error: Error) => error.name);
      const geolocation = new Promise((done, fail) =>
        navigator.geolocation.getCurrentPosition(done, (e) => fail({ name: `code ${e.code}` })),
      );
      return {
        "reading the clipboard": await of(navigator.clipboard.readText()),
        // Asked as a state: a machine without a microphone refuses for that reason.
        microphone: (await navigator.permissions.query({ name: "microphone" as any })).state,
        geolocation: await of(geolocation),
        notifications: await Notification.requestPermission(),
      };
    });
    expect(states).toEqual({
      "reading the clipboard": "NotAllowedError",
      microphone: "denied",
      geolocation: "code 1",
      notifications: "denied",
    });
  });

  test("the built-in editor makes no link of an address in a hover", async ({
    ctPage,
    electronApp,
  }) => {
    await ready(ctPage, electronApp);
    await openSource(ctPage);
    await showHover(ctPage, "https://docs.example.invalid/a");
    const hover = ctPage.locator(".monaco-hover", { hasText: "the documentation" }).first();
    await expect(hover).toBeVisible({ timeout: 20_000 });
    await expect(hover.locator("a")).toHaveCount(0);
  });

  // `sharedEditor: false`, or the palette's Developer: Toggle Shared Editor.
  test.describe("with Monaco as its editor", () => {
    test.use({ launchEnv: { ...withoutPrograms, CODETRACER_SHARED_EDITOR: "0" } });

    test("a link in a hover or the source asks or does nothing, and the menu pastes", async ({ ctPage, electronApp }) => {
      const app = await ready(ctPage, electronApp);
      await openSource(ctPage);
      const got: Record<string, Outcome> = {};
      const click = (url: string, answer: number) =>
        outcomeOf(app, answer, () => clickHoverLink(ctPage, url));
      const web = "https://docs.example.invalid/a?b=c";
      got["web, cancelled"] = await click(web, CANCEL);
      got["web, agreed"] = await click(web, OPEN);
      got["file"] = await click(`file://${otherPage}`, OPEN);
      got["in the source, agreed"] = await outcomeOf(app, OPEN, async () => {
        const text = ctPage.locator(".monaco-editor .view-line", { hasText: SOURCE_LINK }).first();
        const link = text.locator(".detected-link").first();
        // Positive control: Monaco made a link of the address.
        await expect(link).toBeVisible({ timeout: 20_000 });
        await clickAt(ctPage, ".monaco-editor .view-line .detected-link", { key: "ControlOrMeta" });
      });
      // Last: Monaco sets `location` for it, and the test tool's locators then
      // wait for a navigation that the guard has stopped.
      const mail = "mailto:someone@example.invalid";
      // The menu's Paste, which has no permission to lean on.
      await app.evaluate(({ clipboard }) => clipboard.writeText("int from_the_menu;"));
      await ctPage.locator(".monaco-editor .view-line", { hasText: "main" }).first()
        .click({ button: "right" });
      await ctPage.locator(".context-menu-item").filter({ hasText: /^Paste/ }).first().click();
      await expect(ctPage.locator(".monaco-editor .view-line", { hasText: "from_the_menu" }))
        .toHaveCount(1, { timeout: 15_000 });
      got["mail"] = await click(mail, CANCEL);
      expect(got).toEqual({
        "web, cancelled": { ...NOTHING, asked: [web] },
        "web, agreed": { ...NOTHING, asked: [web], opened: [web] },
        mail: { ...NOTHING, asked: [mail] },
        file: NOTHING,
        "in the source, agreed": { ...NOTHING, asked: [SOURCE_LINK], opened: [SOURCE_LINK] },
      });
    });
  });

  test("a frame still shows what the page wrote into it", async ({ ctPage, electronApp }) => {
    await ready(ctPage, electronApp);
    await ctPage.evaluate(() => {
      const frame = document.createElement("iframe");
      frame.id = "guard-own-frame";
      frame.srcdoc = "<!doctype html><p>written by the page</p>";
      document.body.append(frame);
    });
    await expect(ctPage.frameLocator("#guard-own-frame").locator("p")).toHaveText(
      "written by the page",
    );
  });

  test("a hyperlink in a terminal's output asks", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const address = "https://terminal.example.invalid/x";
    // The application's own terminal, made as the main process has it made for
    // an agent; the wrapped constructor only keeps hold of the instance.
    await ctPage.evaluate(() => {
      const g = globalThis as any;
      const Real = g.xtermLib.Terminal;
      g.xtermLib.Terminal = function (options: unknown) {
        return (g.__guardTerminal = new Real(options));
      };
    });
    await ctPage.locator("#menu-root").click();
    await ctPage.locator("#menu-elements > .menu-node-container", { hasText: "View" }).first().hover();
    await ctPage.locator(".ct-menu-item-label", { hasText: "Agent Activity" }).first().click();
    await expect(ctPage.locator(".agent-ha-container").first()).toBeVisible({ timeout: 30_000 });
    await app.evaluate(({ BrowserWindow }) => {
      const [window] = BrowserWindow.getAllWindows();
      window.webContents.send("CODETRACER::acp-create-terminal", {
        id: "guard-terminal",
        sessionId: "agent-session-0",
        params: {},
      });
    });
    await ctPage.waitForFunction(() => !!(globalThis as any).__guardTerminal?.element);
    await ctPage.evaluate((address) => {
      const text = `\r\n\u001b]8;;${address}\u0007the notes\u001b]8;;\u0007`;
      return new Promise<void>((done) => (globalThis as any).__guardTerminal.write(text, done));
    }, address);
    const outcome = await outcomeOf(app, OPEN, () =>
      ctPage.locator(".xterm-rows").getByText("the notes").first().click(),
    );
    expect(outcome).toEqual({ ...NOTHING, asked: [address], opened: [address] });
  });

  test("other ways to leave the page lead nowhere", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const outside = `${site}/page`;
    const got: Record<string, Outcome> = {};
    const want: Record<string, Outcome> = {};
    await app.evaluate(({ session }) => {
      const refused: boolean[] = ((globalThis as any).__downloadsRefused = []);
      // Added after the application's own, so it sees what that one decided.
      session.defaultSession.on("will-download", (event: any) => {
        refused.push(event.defaultPrevented);
        event.preventDefault();
      });
    });
    const way = async (name: string, wanted: Outcome, leave: (url: string) => void, url = outside) => {
      got[name] = await outcomeOf(app, CANCEL, () => ctPage.evaluate(leave as any, url));
      want[name] = wanted;
    };
    const asked = { ...NOTHING, asked: [outside] };
    await way("an empty window", NOTHING, () => void window.open(""));
    await way("a window from a frame", asked, (url) => {
      const frame = document.createElement("iframe");
      document.body.append(frame);
      frame.contentWindow!.open(url);
    });
    await way("the whole page, from a frame", asked, (url) => {
      const frame = document.createElement("iframe");
      document.body.append(frame);
      const link = frame.contentDocument!.createElement("a");
      link.href = url;
      link.target = "_top";
      frame.contentDocument!.body.append(link);
      link.click();
    });
    // form-action 'none' in the page policy's CSP blocks form POST navigations
    // at the renderer level before will-frame-navigate fires, so the guard
    // never sees them.  The form submission still goes nowhere (leftApp:false).
    await way("a form posted outside", NOTHING, (url) => {
      const form = document.createElement("form");
      form.method = "post";
      form.action = url;
      document.body.append(form);
      form.submit();
    });
    for (const [name, how] of Object.entries({
      "a middle click": { button: "middle" },
      "a click with Control": { key: "ControlOrMeta" },
      "a click with Shift": { key: "Shift" },
    } as const)) {
      for (const [kind, url] of Object.entries({ web: outside, file: `file://${otherPage}` })) {
        await ctPage.evaluate((url) => {
          document.getElementById("guard-link")?.remove();
          const link = document.createElement("a");
          link.id = "guard-link";
          link.textContent = "a link";
          link.href = url;
          link.style.cssText = "position:fixed;left:400px;top:200px;z-index:99999";
          document.body.append(link);
        }, url);
        got[`${name}: ${kind}`] = await outcomeOf(app, CANCEL, () =>
          clickAt(ctPage, "#guard-link", how));
        want[`${name}: ${kind}`] = kind === "web" ? asked : NOTHING;
      }
    }
    await ctPage.evaluate(() => document.getElementById("guard-link")?.remove());
    await way("a refresh", asked, (url) => {
      const meta = document.createElement("meta");
      meta.httpEquiv = "refresh";
      meta.content = `0;url=${url}`;
      document.head.append(meta);
    });
    await way("a document in the address", NOTHING, (url) => {
      window.location.href = url;
    }, "data:text/html,elsewhere");
    await way("a document made by the page", NOTHING, () => {
      window.location.href = URL.createObjectURL(new Blob(["elsewhere"], { type: "text/html" }));
    });
    await way("a download", NOTHING, (url) => {
      const link = document.createElement("a");
      link.href = url;
      link.download = "file.html";
      document.body.append(link);
      link.click();
    }, `${site}/download`);
    expect(got).toEqual(want);
    // Refused, not merely unseen. The request itself may reach the server.
    expect(await app.evaluate(() => (globalThis as any).__downloadsRefused)).toEqual([true]);
    expect(visits.filter((visit) => visit !== "/download")).toEqual([]);
  });

  test("a script address opens no window", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    for (const button of ["left", "middle"] as const) {
      await ctPage.evaluate((blank) => {
        (globalThis as any).__scriptLinkRan = false;
        document.getElementById("script-link")?.remove();
        const link = document.createElement("a");
        link.id = "script-link";
        link.textContent = "a script link";
        link.setAttribute("href", "javascript:void(globalThis.__scriptLinkRan = true)");
        if (blank) link.target = "_blank";
        link.style.cssText = "position:fixed;left:400px;top:200px;z-index:99999";
        document.body.append(link);
      }, button === "left");
      const outcome = await outcomeOf(app, OPEN, () =>
        clickAt(ctPage, "#script-link", { button }),
      );
      expect(outcome, button).toEqual(NOTHING);
      expect(await ctPage.evaluate(() => (globalThis as any).__scriptLinkRan), button).toBe(false);
    }
  });

  test("an empty page gives way to the application's", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const address = () => app.evaluate(({ BrowserWindow }) =>
      BrowserWindow.getAllWindows().map((w: any) => w.webContents.getURL().split("#")[0]));
    const home = await address();
    await ctPage.evaluate(() => {
      (globalThis as any).__beforeLeaving = true;
      window.location.href = "about:blank";
    });
    await expect
      .poll(() => ctPage.evaluate(() => [
        (globalThis as any).__beforeLeaving, document.querySelector("#menu") !== null,
      ]).catch(() => "loading"), { timeout: 60_000 })
      .toEqual([undefined, true]);
    expect(await address()).toEqual(home);
  });

  test("the developer tools open", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const tools = await app.evaluate(async ({ BrowserWindow }) => {
      const contents = BrowserWindow.getAllWindows()[0].webContents;
      const opened = new Promise((done) => contents.once("devtools-opened", done));
      contents.openDevTools({ mode: "detach" });
      await opened;
      const page = contents.devToolsWebContents!;
      for (let i = 0; i < 100 && page.isLoading(); i++) await new Promise((d) => setTimeout(d, 100));
      const drawn = await page.executeJavaScript("document.body.childElementCount > 0");
      const url = page.getURL();
      contents.closeDevTools();
      return { drawn, url };
    });
    expect(tools.url).toMatch(/^devtools:/);
    expect(tools.drawn).toBe(true);
  });

  /** Try every way out of `page`, one of the app's later windows, and say what each should do. */
  async function waysOutOf(app: ElectronApplication, page: Page) {
    const got: Record<string, Outcome> = {};
    const want: Record<string, Outcome> = {};
    for (const [way, leave] of Object.entries(WAYS)) {
      for (const [kind, url] of Object.entries({ web: `${site}/page`, file: `file://${otherPage}` })) {
        got[`${way}: ${kind}`] = await outcomeOf(app, CANCEL, () => page.evaluate(leave as any, url));
        want[`${way}: ${kind}`] = kind === "web" ? { ...NOTHING, asked: [url] } : NOTHING;
      }
    }
    return { got, want };
  }

  test("a second window of the application opens and is held as the first", async ({
    ctPage,
    electronApp,
  }) => {
    const app = await ready(ctPage, electronApp);
    const opened = app.waitForEvent("window");
    await ctPage.locator(".lm_goldenlayout .lm_tab").filter({ hasText: "VCS" }).first()
      .click({ button: "right" });
    await ctPage.locator(".context-menu-item").filter({ hasText: /Send to New Window/ }).first().click();
    const second = await opened;
    await second.waitForSelector(".lm_goldenlayout .lm_tab", { timeout: 60_000 });
    const { got, want } = await waysOutOf(app, second);
    expect(got).toEqual(want);
    expect(visits).toEqual([]);
  });

  test("the install window opens and is held as the first", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    const opened = app.waitForEvent("window");
    // What the notification that offers the installation sends.
    await ctPage.evaluate(() =>
      (globalThis as any).require("electron").ipcRenderer.send("CODETRACER::install-ct", {}));
    const install = await opened;
    await install.waitForLoadState();
    // Positive control: this is the install window, with its own page.
    expect(new URL(install.url()).pathname).toMatch(/\/subwindow\.html$/);
    const { got, want } = await waysOutOf(app, install);
    expect(got).toEqual(want);
    expect(visits).toEqual([]);
  });

  test("the page still reloads and moves within itself", async ({ ctPage, electronApp }) => {
    const app = await ready(ctPage, electronApp);
    await ctPage.evaluate(() => {
      (globalThis as any).__beforeReload = true;
      window.location.hash = "somewhere";
    });
    expect(await ctPage.evaluate(() => window.location.hash)).toBe("#somewhere");
    const outcome = await outcomeOf(app, CANCEL, () =>
      ctPage.evaluate(() => window.location.reload()),
    );
    expect(outcome).toEqual(NOTHING);
    await expect
      .poll(() => ctPage.evaluate(() => (globalThis as any).__beforeReload).catch(() => "gone"), {
        timeout: 60_000,
      })
      .toBeUndefined();
  });
});
