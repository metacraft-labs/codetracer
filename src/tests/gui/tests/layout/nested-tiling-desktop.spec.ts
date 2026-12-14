/**
 * The desktop as a nested-tiling app (Nested-Tiling-Protocol §6; PLAT-98
 * deliverable 3), end to end: the real Electron app is launched with
 * `NESTED_TILING_SOCKET` naming a Unix socket this spec listens on, and the
 * spec is the window manager. It speaks the binary framing of §6.2 itself
 * (a few lines below, written from the spec, not from CodeTracer's codec),
 * so a codec bug on CodeTracer's side cannot hide behind the same bug here.
 *
 *  - `hello` registers the window by its X11 window id;
 *  - after `welcome`, `gesture` focus-left from the leftmost stack is
 *    answered `at-edge` and the focus stays; focus-right is `handled` and
 *    the focused stack changes;
 *  - `enter` from the left focuses the leftmost stack again;
 *  - the app's own focus-left there (`Ctrl+K Ctrl+Left`) is at its edge and
 *    reaches the spec as `pass` (focus, left).
 */
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";

import { test, expect, codetracerInstallDir } from "../../lib/fixtures";

const testFolder = path.join(codetracerInstallDir, "test-programs");
const socketPath = path.join(os.tmpdir(), `ct-nested-${process.pid}.sock`);

// ---- §6.2, from the spec -------------------------------------------------

function varint(v: number): number[] {
  const out: number[] = [];
  do {
    let b = v & 0x7f;
    v = Math.floor(v / 128);
    if (v > 0) b |= 0x80;
    out.push(b);
  } while (v > 0);
  return out;
}
function str(s: string): number[] {
  const bytes = [...Buffer.from(s, "utf8")];
  return [...varint(bytes.length), ...bytes];
}
function frame(type: number, payload: number[]): Buffer {
  const header = [0x4e, 0x54, 1, type,
    payload.length & 0xff, (payload.length >> 8) & 0xff,
    (payload.length >> 16) & 0xff, (payload.length >>> 24) & 0xff];
  return Buffer.from([...header, ...payload]);
}
const welcome = () => frame(2, [...varint(1), ...varint(1000)]);
const gesture = (id: number, window: string, op: number, dir: number) =>
  frame(3, [...varint(id), ...str(window), op, dir, ...varint(0)]);
const enter = (window: string, fromSide: number, along: number) =>
  frame(5, [...str(window), fromSide, along & 0xff, along >> 8]);

class Reader {
  at = 0;
  constructor(readonly b: Buffer) {}
  u8() { return this.b[this.at++]; }
  varint() {
    let v = 0, mul = 1, byte;
    do { byte = this.u8(); v += (byte & 0x7f) * mul; mul *= 128; } while (byte & 0x80);
    return v;
  }
  str() { const n = this.varint(); const s = this.b.subarray(this.at, this.at + n).toString("utf8"); this.at += n; return s; }
}
type Frame = { type: number; payload: Buffer };

/** The window manager's side: one connection, frames in arrival order. */
class Host {
  server: net.Server;
  conn: net.Socket | null = null;
  buffer = Buffer.alloc(0);
  frames: Frame[] = [];
  constructor(file: string) {
    try { fs.unlinkSync(file); } catch {}
    this.server = net.createServer((c) => {
      this.conn = c;
      c.on("data", (d) => {
        this.buffer = Buffer.concat([this.buffer, d]);
        while (this.buffer.length >= 8) {
          const len = this.buffer.readUInt32LE(4);
          if (this.buffer.length < 8 + len) break;
          this.frames.push({ type: this.buffer[3], payload: this.buffer.subarray(8, 8 + len) });
          this.buffer = this.buffer.subarray(8 + len);
        }
      });
    });
    this.server.listen(file);
  }
  async next(type: number, timeoutMs = 20_000): Promise<Frame> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const i = this.frames.findIndex((f) => f.type === type);
      if (i >= 0) return this.frames.splice(i, 1)[0];
      await new Promise((r) => setTimeout(r, 20));
    }
    throw new Error(`no frame of type ${type} within ${timeoutMs} ms`);
  }
  send(b: Buffer) { this.conn!.write(b); }
  close() { this.conn?.destroy(); this.server.close(); }
}

let host: Host;
test.beforeAll(() => { host = new Host(socketPath); });
test.afterAll(() => { host?.close(); try { fs.unlinkSync(socketPath); } catch {} });

async function focusedTitles(page: any): Promise<string[]> {
  return page.evaluate(() => {
    const h = document.querySelector(".lm_header.lm_focused");
    const st = h ? h.closest(".lm_stack") : null;
    return st ? [...st.querySelectorAll(":scope > .lm_header .lm_tab .lm_title")]
      .map((t) => (t.textContent ?? "").trim()) : [];
  });
}

test.describe("Nested tiling: the desktop answers a window manager", () => {
  test.setTimeout(180_000);
  test.use({
    launchMode: "edit",
    editFolderPath: testFolder,
    deploymentMode: "electron",
    launchEnv: { NESTED_TILING_SOCKET: socketPath },
  });

  test("hello, gestures, enter and pass over the real socket", async ({ ctPage }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });

    const hello = new Reader((await host.next(1)).payload);
    expect(hello.varint()).toBe(1);
    expect(hello.str()).toBe("codetracer");
    expect(hello.varint()).toBe(1);
    const window = hello.str();
    expect(window).toMatch(/^0x[0-9a-f]+$/);
    expect(hello.u8()).toBe(0); // X11
    host.send(welcome());

    // The leftmost stack (the Files / VCS stack) has the focus.
    await ctPage.locator(".lm_tab", { hasText: /files/i }).first().click();
    const files = await focusedTitles(ctPage);
    expect(files.length).toBeGreaterThan(0);

    host.send(gesture(1, window, 1, 1)); // focus, left
    let a = new Reader((await host.next(4)).payload);
    expect(a.varint()).toBe(1);
    expect(a.u8()).toBe(1); // at-edge
    expect(await focusedTitles(ctPage)).toEqual(files);

    host.send(gesture(2, window, 1, 2)); // focus, right
    a = new Reader((await host.next(4)).payload);
    expect(a.varint()).toBe(2);
    expect(a.u8()).toBe(0); // handled
    await expect.poll(() => focusedTitles(ctPage)).not.toEqual(files);

    host.send(enter(window, 1, 32768)); // from the left
    await expect.poll(() => focusedTitles(ctPage)).toEqual(files);

    await ctPage.keyboard.press("Control+K");
    await ctPage.keyboard.press("Control+ArrowLeft");
    const pass = new Reader((await host.next(6)).payload);
    expect(pass.str()).toBe(window);
    expect(pass.u8()).toBe(1); // focus
    expect(pass.u8()).toBe(1); // left
  });
});
