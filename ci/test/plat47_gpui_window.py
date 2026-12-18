#!/usr/bin/env python3
"""PLAT-47 part B — the GPUI window at desktop parity, from a REAL window.

    python3 ci/test/plat47_gpui_window.py capture   # inside a headless sway
    python3 ci/test/plat47_gpui_window.py record    # frames -> committed JSON

`capture` (run by `ci/test/plat47-gpui-window.sh`, which starts the headless
sway) opens the windowed `codetracer-gpui` and drives it the way a user does:
a REAL pointer — a virtual pointer DEVICE on the compositor's own seat
(isonim-gpui's `build/virtual-pointer`, `zwlr_virtual_pointer_v1`), so every
press, motion, release and wheel turn reaches the window through the
compositor's routing — and a REAL key (`wtype`, the compositor's virtual
keyboard). After every step it waits for the window to SETTLE (two identical
`grim` grabs) and keeps the frame:

  session A — `calc`, Debug mode, run from a git repository holding a
  modified, an added and an untracked file (`scripts/plat47-vcs-fixture.sh`):
    pristine        the first screen before any input (no focus outline: it
                    is an overlay shown after the first press)
    base            after one press on the editor's body (editor colours,
                    its focus outline, tabs)
    resize-live     a divider pressed and dragged 80 px, the button HELD
    resize-done     ... released
    press-body      a press and release inside the editor's body (no divider)
    drop-base       the arrangement before a tab drag
    drop-pressed    the Variables tab pressed, not yet moved (it is focused)
    drop-lifted     ... moved straight past the layout's right edge: the pane
                    lifted out (PLAT-51) and nothing indicated
    drop-split      ... over the editor's right edge
    drop-whole      ... over the editor's centre (the smaller middle: a join)
    drop-slot       ... over the Call Trace stack's second tab
    drop-dock       ... over the window's left margin (the ground's band)
    drop-cancel     Esc pressed, the button still held
    drop-released   the button released after the cancel
    drop-commit     a second drag, released over the editor's right edge
    vcs             a click on the VCS tab, then the editor's body: the
                    Files stack stays unfocused for the tab-colour comparison
    vcs-refresh     a new untracked file written into the repository by
                    another program, then the pane's refresh interval waited
                    out: the pane lists it without any input
    dock-committed  the Variables tab's pin icon pressed: docked to the
                    footer, it is a label there (a drop docks nothing since
                    PLAT-51)
    dock-revealed   the pointer resting on that label: the pane drawn over
                    the tree (a click would dock it open)
    dock-dismissed  Esc: the tree exactly as before the reveal
  session B — `call_pages` (603 calls):
    pages-base      the first screen
    pages-end       the wheel turned over the call trace until it stops moving

The window writes its geometry (`CODETRACER_GPUI_GEOMETRY_OUT`) so this
script can AIM — which tab to press, where a divider is. Every VERDICT the
record carries is read from the frames' pixels (and OCR, and the layout
document the window saved), never from that file: the regions a drop tinted
are the pixels that CHANGED against the lifted frame, compared with the
editor's own box found by its focus outline.

`record` measures the frames and writes
`src/tests/visual/plat47-gpui-window.json`, which
`src/frontend/gpui/tests/test_plat47_gpui_window.nim` asserts over — the
measure-locally-commit-the-measurement arrangement PLAT-40/41/44/45 use,
because a compositor is not a CI dependency.

Prerequisites are refused BY NAME, never skipped.
"""

from collections import Counter
import json
import os
import shutil
import subprocess
import sys
import time

# Every lane types through ci/test/wtype-keys.sh, which primes each new
# virtual keyboard and waits before the keys (its header has why).
WTYPE_KEYS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "wtype-keys.sh")


def wtype_keys(args, lead_ms=400, prime=True, popen=False):
    env = dict(os.environ, WTYPE_LEAD_MS=str(lead_ms), WTYPE_PRIME="1" if prime else "0")
    cmd = ["bash", WTYPE_KEYS] + list(args)
    if popen:
        return subprocess.Popen(cmd, env=env)
    return subprocess.run(cmd, env=env, check=True)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
WS = os.path.dirname(ROOT)
ISONIM_GPUI = os.environ.get("ISONIM_GPUI_DIR", os.path.join(WS, "isonim-gpui"))
OUT = os.path.join(ROOT, "build", "plat47-gpui")
BIN = os.environ.get("CODETRACER_PLAT47_BIN",
                     os.path.join(ROOT, "build", "bin", "codetracer-gpui-window"))
CALC = os.path.join(ROOT, "test-logs", "tui-fixtures", "calc-2f0db4f45192")
PAGES = os.path.join(ROOT, "test-logs", "tui-fixtures", "call_pages-d6745afd1e2e")
VPOINTER = os.path.join(ISONIM_GPUI, "build", "virtual-pointer")
RECORD = os.path.join(ROOT, "src", "tests", "visual", "plat47-gpui-window.json")
FRAME_W, FRAME_H = 1920, 1080
POLL_S = 0.7
SETTLE_MAX_S = 150

# The colours the record classifies pixels by: the chrome's and the
# generated editor theme's (Dark). Read here from the same sources the
# window paints from would make the record agree with the code by
# construction, so they are the DESKTOP's measured values instead
# (`src/tests/visual/answers/plat47-desktop-parity.electron.json`), loaded
# in `record`.
# PLAT-51 (the user: the focus contrast SUBTLER): the native front-ends'
# focus colour is no longer the desktop's measured outline (#565656) but one
# step down the design system's border ramp, ui/border/secondary — a
# declared deviation (Native-Front-End-Parity.md §2), so it is named here.
FOCUS_RING = (0x3a, 0x3a, 0x3a)
RING_CORNER = 8
  # The outline's rounded corners (6 px) and their antialiasing, left out of
  # every side's measurement.
EDITOR_GUTTER = 110
  # `leaves.EditorGutterPx`: the editor's gutter (Monaco's lanes).
INDENT_GUIDE = (0x4f, 0x4f, 0x4f)
  # The editor's indent guides (`leaves.IndentGuideColour`, the desktop's
  # `editorIndentGuide` on its ground) — the colour PLAT-47 B1 removed as a
  # full-width BAND is the guides' now, so a 4f pixel is only a defect when
  # it is part of a band.


# ---------------------------------------------------------------------------
# Frames
# ---------------------------------------------------------------------------

def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    parts = data.split(b"\n", 3)
    w, h = (int(v) for v in parts[1].split())
    return w, h, parts[3]


def px(frame, x, y):
    w, _, raster = frame
    i = (y * w + x) * 3
    return raster[i], raster[i + 1], raster[i + 2]


def grab(path):
    subprocess.run(["grim", "-t", "ppm", path], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def settle(name):
    """Two consecutive identical, non-blank grabs; kept as `<name>.ppm`."""
    prev = os.path.join(OUT, name + ".prev.ppm")
    cur = os.path.join(OUT, name + ".cur.ppm")
    same = 0
    waited = 0.0
    while waited < SETTLE_MAX_S:
        time.sleep(POLL_S)
        waited += POLL_S
        try:
            grab(cur)
        except subprocess.CalledProcessError:
            continue
        if os.path.exists(prev) and open(prev, "rb").read() == open(cur, "rb").read():
            same += 1
        else:
            same = 0
        os.replace(cur, prev)
        if same >= 2:
            raster = read_ppm(prev)[2]
            if max(raster[::97]) > 40:
                os.replace(prev, os.path.join(OUT, name + ".ppm"))
                print(f"  {name}: settled after {waited:.1f}s", flush=True)
                return True
    print(f"  {name}: DID NOT SETTLE in {SETTLE_MAX_S}s", flush=True)
    return False


# ---------------------------------------------------------------------------
# The window and the input devices
# ---------------------------------------------------------------------------

def handled(win):
    """How many pointer and key events the window has handled (its geometry
    report's `input.handled`); -1 from a window that does not report it."""
    try:
        return win.geom().get("input", {}).get("handled", -1)
    except (OSError, ValueError):
        return -1


def frames(win):
    """(drawn, changedAt): how many frames the window has DRAWN (the shim's
    monotonic count, `input.frames`, the report rewritten after each drawn
    frame) and that count when its state last CHANGED (`input.changedAt`: an
    input handled, a refresh applied, a redraw asked for). (-1, -1) from a
    window that does not report them."""
    try:
        inp = win.geom().get("input", {})
        return inp.get("frames", -1), inp.get("changedAt", -1)
    except (OSError, ValueError):
        return -1, -1


def drawn_after_change(win, what, ceiling_s=60.0):
    """Wait until the window has drawn a frame AFTER its last state change.
    Under load a window that has handled an input but not drawn it shows the
    old frame, and the old frame is STILL: `settle` alone grabbed pre-move and
    pre-Esc frames that way (load loop #2 under generated load, 2026-11-21:
    drop-split 0 changed pixels, the cancel still tinted). The report carries
    both counts, so this holds however late it looks. A window that does not
    report them is not waited for."""
    deadline = time.time() + ceiling_s
    while time.time() < deadline:
        drawn, changed = frames(win)
        if drawn < 0 or changed < 0 or drawn > changed:
            return
        time.sleep(0.05)
    raise RuntimeError(f"PLAT-47: the window drew no frame after {what} "
                       f"within {ceiling_s:.0f}s")


def keys(win):
    """How many KEY events the window has handled (`input.keys`), apart from
    pointer events. `key_handled` decides by this whether its key arrived:
    by `handled`, a pointer event the compositor delivered late read as the
    key, and a lost Esc was never sent again (load-loop run #1 under
    generated load, 2026-11-21: "the window never handled Esc during the
    drag within 60s", the drag still active, no key in the window's trace).
    -1 from a window that does not report it."""
    try:
        return win.geom().get("input", {}).get("keys", -1)
    except (OSError, ValueError):
        return -1


def await_geom(win, what, pred, ceiling_s=60.0):
    """Wait until the window's geometry report satisfies `pred`, with a
    generous ceiling; a state that never comes is a failure, named."""
    deadline = time.time() + ceiling_s
    while time.time() < deadline:
        try:
            if pred(win.geom()):
                return
        except (OSError, ValueError):
            pass
        time.sleep(0.1)
    raise RuntimeError(f"PLAT-47: the window never showed {what} within {ceiling_s:.0f}s")


def await_input(win, before, what, pointer=None, gesture_active=None,
                revealing=None, ceiling_s=60.0):
    """Wait until the window has HANDLED the input just sent — its report
    counts more events than `before`, at `pointer` (within 2 px) and with the
    gesture state asked for — and drawn after it. A still screen is not that:
    under load the grabs can agree on a frame the window has not redrawn yet
    (an Esc's cancel measured as the drag it cancelled). A state that never
    comes within the generous ceiling is a failure, named."""
    if before < 0:
        return
    deadline = time.time() + ceiling_s
    while time.time() < deadline:
        try:
            g = win.geom()
        except (OSError, ValueError):
            time.sleep(0.1)
            continue
        inp = g.get("input", {})
        ok = inp.get("handled", -1) > before
        if ok and pointer is not None:
            px_, py_ = inp.get("pointer", [-9, -9])
            ok = abs(px_ - pointer[0]) <= 2 and abs(py_ - pointer[1]) <= 2
        if ok and gesture_active is not None:
            ok = g.get("gesture", {}).get("active") == gesture_active
        if ok and revealing is not None:
            ok = g.get("gesture", {}).get("revealing") == revealing
        if ok:
            # Handled, in the state asked for: now a frame DRAWN after it.
            drawn_after_change(win, what, max(1.0, deadline - time.time()))
            return
        time.sleep(0.1)
    raise RuntimeError(f"PLAT-47: the window never handled {what} within {ceiling_s:.0f}s")


class Window:
    def __init__(self, sid, trace, cwd, extra_env=None):
        self.sid = sid
        self.state = os.path.join(OUT, sid + "-state")
        os.makedirs(self.state, exist_ok=True)
        self.geometry = os.path.join(OUT, sid + ".geometry.json")
        env = dict(os.environ)
        env.update({
            "CODETRACER_TUI_LAYOUT_DIR": self.state,
            "CODETRACER_GPUI_GEOMETRY_OUT": self.geometry,
            "CODETRACER_GPUI_GESTURE_TRACE": "1",
        })
        env.update(extra_env or {})
        self.log = open(os.path.join(OUT, sid + ".run.log"), "w")
        self.proc = subprocess.Popen(
            [BIN, "--quit-after-ms=600000", f"--width={FRAME_W}",
             f"--height={FRAME_H}", "--plan-out=" + os.path.join(OUT, sid + ".plan.json"),
             trace],
            cwd=cwd, env=env, stdout=self.log, stderr=subprocess.STDOUT)

    def geom(self):
        with open(self.geometry) as f:
            return json.load(f)

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.log.close()


class Pointer:
    """The compositor's own pointer: `virtual-pointer <w> <h>` on stdin."""

    def __init__(self):
        self.proc = subprocess.Popen([VPOINTER, str(FRAME_W), str(FRAME_H)],
                                     stdin=subprocess.PIPE, text=True)

    def send(self, *cmds):
        for c in cmds:
            self.proc.stdin.write(c + "\n")
        self.proc.stdin.flush()

    def move(self, x, y, steps=6, pause_ms=40):
        """Glide to (x, y) in `steps` motions, as a hand does."""
        x0, y0 = getattr(self, "at", (x, y))
        for i in range(1, steps + 1):
            self.send(f"abs {x0 + (x - x0) * i // steps} {y0 + (y - y0) * i // steps}",
                      f"sleep {pause_ms}")
        self.at = (x, y)

    def jump(self, x, y):
        self.send(f"abs {x} {y}", "sleep 120")
        self.at = (x, y)

    def close(self):
        self.send("quit")
        self.proc.stdin.close()
        self.proc.wait(timeout=20)


def key(name, lead_ms=400):
    # PRIME the virtual keyboard (a new one can lose its first key while the
    # client is still receiving its keymap — PLAT-38's measurement), then
    # the key, `lead_ms` after the priming.
    wtype_keys(["-k", name], lead_ms=lead_ms)


KEY_LEADS_MS = (400, 3000, 10000)
    # The wait between a new virtual keyboard's priming and its key, per
    # attempt. A retry with the SAME lead repeats the loss: under generated
    # load (25 workers on the capture's 6 CPUs) the window took none of three
    # Esc keys sent 400 ms after their keyboards (`input.keys` 0 throughout,
    # no `window key` in its trace). Each attempt gives the client longer to
    # take the keymap.


def key_handled(win, name, what, retry_s=15.0, tries=len(KEY_LEADS_MS), **want):
    """`key(name)`, then `await_input` for it. A key the window never COUNTS
    (its `input.handled` unchanged) was lost on the way: a new virtual
    keyboard under load can drop its key while the client is still taking
    its keymap, and the prime does not always cover it. Such a key is sent
    again, at most `tries` times. A key that WAS counted is never repeated,
    so a second Esc cannot act on the state the first one produced
    (codetracer-pm issue 2026-11-20, "The plat47 capture and the plat70f PTY
    suite fail under load": "the window never handled Esc during the drag"
    at load 106)."""
    n = handled(win)
    # By the window's KEY count: its `handled` also moves for a late pointer
    # event. A window too old to report `keys` falls back to `handled`.
    count = keys if keys(win) >= 0 else handled
    k = count(win)
    for attempt in range(tries):
        lead = KEY_LEADS_MS[min(attempt, len(KEY_LEADS_MS) - 1)]
        key(name, lead_ms=lead)
        deadline = time.time() + retry_s + lead / 1000.0
        while time.time() < deadline and count(win) <= k:
            time.sleep(0.1)
        if count(win) > k:
            break
        print(f"  {what}: the window did not count the key "
              f"(sent {lead} ms after its keyboard); sent again", flush=True)
    await_input(win, n, what, **want)


def settle_until(name, holds, ceiling_s=60.0):
    """`settle(name)` until `holds(frame)` is true of the settled frame, with
    a generous ceiling. Two identical grabs are not the state a step asks
    for: under load the window can show the same frame twice before it has
    handled the input sent just before, and the settle then keeps the frame
    from before that input. At load 105 the first press's frame was kept
    without the focus outline the press draws (codetracer-pm issue
    2026-11-20). The last settle stands either way, and the record reads it."""
    deadline = time.time() + ceiling_s
    while True:
        result = settle(name)
        path = os.path.join(OUT, name + ".ppm")
        if result and os.path.exists(path) and holds(read_ppm(path)):
            return result
        if time.time() >= deadline:
            return result
        time.sleep(POLL_S)


def centre(r):
    x, y, w, h = r
    return x + w // 2, y + h // 2


def hover_reveal(win, ptr, rect):
    """Reveal a docked pane the desktop's way (PLAT-49 part B): the pointer
    RESTS on its strip label past the hover-preview delay (300 ms,
    `auto_hide_hover.HoverPreviewDelayMs`), then moves into the overlay,
    which keeps it shown. A click on a label docks the pane open instead.
    Answers the revealed geometry, or None."""
    lx, ly = centre(rect)
    ptr.jump(lx - 2, ly)
    ptr.move(lx, ly, steps=2)
    rv = None
    # The reveal is waited for with a generous ceiling: the preview delay is
    # 300 ms, but a loaded host answers late.
    for _ in range(300):
        time.sleep(0.2)
        rv = win.geom().get("revealed")
        if rv:
            break
    if rv:
        # The geometry says the pane is revealed as soon as the window decided
        # it; the frame that DRAWS it may still be pending. Waiting only for the
        # geometry, a capture under load grabbed the pre-reveal frame: "changed
        # @[]" between dock-committed and dock-revealed (2026-11-23 and
        # 2026-11-24, one run of five each, 50 stress-ng workers).
        drawn_after_change(win, "the docked pane revealed by the hover")
        ptr.move(*centre(rv["rect"]), steps=3, pause_ms=20)
        time.sleep(0.4)
        drawn_after_change(win, "the pointer moved into the revealed pane")
    return rv


def node_of(geom, pane):
    for n in geom["nodes"]:
        if n["kind"] == "tabs" and pane in n["panes"]:
            return n
    raise SystemExit(f"PLAT-47: {pane} is not drawn")


# ---------------------------------------------------------------------------
# capture
# ---------------------------------------------------------------------------

def capture():
    for path, what in ((BIN, "the windowed codetracer-gpui"), (CALC, "the calc recording"),
                       (PAGES, "the call_pages recording"),
                       (VPOINTER, "isonim-gpui's build/virtual-pointer "
                                  "(scripts/build-virtual-pointer.sh)")):
        if not os.path.exists(path):
            sys.exit(f"PLAT-47: refusing to capture — {what} is missing at {path}")
    for tool in ("grim", "wtype"):
        if shutil.which(tool) is None:
            sys.exit(f"PLAT-47: refusing to capture — '{tool}' is not on PATH")
    if os.path.isdir(OUT):
        shutil.rmtree(OUT)
    os.makedirs(OUT)
    # Persist the capture host, never infer it later from the recorder host.
    # Monaco's default at 16 px is platform-specific (fontInfo.js).
    with open(os.path.join(OUT, "capture-context.json"), "w") as f:
        json.dump({"platform": sys.platform, "editorFontPx": 16,
                   "editorRowPx": 24 if sys.platform == "darwin" else 22}, f)
    repo = os.path.join(OUT, "vcs-repo")
    subprocess.run(["bash", os.path.join(ROOT, "scripts", "plat47-vcs-fixture.sh"), repo],
                   check=True, stdout=subprocess.DEVNULL)
    steps = {}

    # ---------------- session A: calc, from the fixture repository ----------
    win = Window("a", CALC, repo)
    ptr = Pointer()
    try:
        # The first screen BEFORE any input: since 2026-10-17 the focus
        # outline is an overlay shown only after the first press (the
        # desktop's `.ct-selected-outline`), so no pane is outlined here.
        steps["pristine"] = settle("pristine")
        g = win.geom()
        # One press on the editor's body (its caret placed, nothing else):
        # the editor is focused and its outline drawn — the first screen
        # every later frame is compared with.
        eb = node_of(g, "editor")["body"]
        bx0, by0 = eb[0] + eb[2] // 2, eb[1] + eb[3] - 40
        ptr.jump(bx0, by0)
        n = handled(win)
        ptr.send("down", "sleep 120", "up", "sleep 300")
        await_input(win, n, "the first press on the editor's body", pointer=(bx0, by0))
        steps["base"] = settle_until(
            "base", lambda f: ring_box(f, FOCUS_RING) is not None)
        shutil.copy(win.geometry, os.path.join(OUT, "a-base.geometry.json"))
        g = win.geom()
        # --- deliverable 5: the divider between Files and the editor.
        div = next(d for d in g["dividers"] if d["container"] == "" and d["index"] == 0)
        dx, dy = centre(div["rect"])
        ptr.jump(dx, dy)
        ptr.send("down", "sleep 150")
        n = handled(win)
        ptr.move(dx + 80, dy)
        await_input(win, n, "the divider dragged 80 px", pointer=(dx + 80, dy))
        steps["resize-live"] = settle("resize-live")
        n = handled(win)
        ptr.send("up", "sleep 200")
        await_input(win, n, "the divider released")
        steps["resize-done"] = settle("resize-done")
        g = win.geom()
        eb = node_of(g, "editor")["body"]
        bx, by = centre(eb)
        ptr.jump(bx, by)
        ptr.send("down", "sleep 150")
        ptr.move(bx + 80, by)
        n = handled(win)
        ptr.send("up", "sleep 200")
        await_input(win, n, "the press on the editor's body released",
                    pointer=(bx + 80, by))
        steps["press-body"] = settle("press-body")

        # --- deliverable 6: the Variables tab over the four drop kinds.
        steps["drop-base"] = settle("drop-base")
        shutil.copy(win.geometry, os.path.join(OUT, "a-drop.geometry.json"))
        g = win.geom()
        state = node_of(g, "state")
        sx, sy = centre(state["tabs"][0])
        # PLAT-51: GoldenLayout's drag proxy LIFTS the pane out before
        # anything is measured, so the window is laid out again without it.
        # The first motion past the slop goes straight past the layout's
        # right edge, where a fresh drag finds no drop area: the lifted
        # arrangement with nothing indicated (and the ghost label off the
        # frame) — the frame each drop's tint is read against, and the
        # geometry its targets are aimed in.
        ptr.jump(sx, sy)
        n = handled(win)
        ptr.send("down", "sleep 150")
        await_input(win, n, "the press on the Variables tab", pointer=(sx, sy))
        # The press alone, before any motion: it focuses the Variables pane
        # (its outline and strip), and is the frame `Esc` must restore.
        steps["drop-pressed"] = settle("drop-pressed")
        n = handled(win)
        ptr.jump(FRAME_W - 2, FRAME_H // 2)
        await_input(win, n, "the tab lifted past the layout's edge",
                    pointer=(FRAME_W - 2, FRAME_H // 2), gesture_active=True)
        steps["drop-lifted"] = settle("drop-lifted")
        shutil.copy(win.geometry, os.path.join(OUT, "a-lift.geometry.json"))
        g = win.geom()
        eb = node_of(g, "editor")["body"]
        ct = node_of(g, "calltrace")
        targets = {
            "drop-split": (eb[0] + eb[2] - 4, eb[1] + eb[3] // 2),
            "drop-whole": centre(eb),
            "drop-slot": centre(ct["tabs"][1]),
            "drop-dock": (4, FRAME_H // 2),
        }
        pointers = {}
        for name, (tx, ty) in targets.items():
            n = handled(win)
            ptr.move(tx, ty)
            await_input(win, n, f"the tab over {name}", pointer=(tx, ty),
                        gesture_active=True)
            pointers[name] = [tx, ty]
            steps[name] = settle(name)
        key_handled(win, "Escape", "Esc during the drag", gesture_active=False)
        steps["drop-cancel"] = settle("drop-cancel")
        n = handled(win)
        ptr.send("up", "sleep 200")
        await_input(win, n, "the release after Esc")
        steps["drop-released"] = settle("drop-released")
        # A second drag, released: the split is committed. Lifted the same
        # way first, so the target is where it was aimed above.
        ptr.jump(sx, sy)
        ptr.send("down", "sleep 150")
        n = handled(win)
        ptr.jump(FRAME_W - 2, FRAME_H // 2)
        await_input(win, n, "the second drag's lift", pointer=(FRAME_W - 2, FRAME_H // 2),
                    gesture_active=True)
        tx, ty = targets["drop-split"]
        n = handled(win)
        ptr.move(tx, ty)
        await_input(win, n, "the second drag over its split", pointer=(tx, ty),
                    gesture_active=True)
        n = handled(win)
        ptr.send("sleep 300", "up", "sleep 300")
        await_input(win, n, "the second drag released", gesture_active=False)
        steps["drop-commit"] = settle("drop-commit")
        # --- deliverable 4: a click on the VCS tab.
        g = win.geom()
        files = node_of(g, "vcs")
        # The tab's press area (`titles`), clear of its pin: with four tabs
        # in the stack the tab's centre is its pin icon's.
        vx, vy = centre(files.get("titles", files["tabs"])[files["panes"].index("vcs")])
        # Each click is waited for as HANDLED (counted at its point), not for
        # a fixed time: at load 106-120 the editor's click had not been
        # handled when the frame was read, and the focus ring was still on
        # the Files/VCS stack the tab click had focused.
        ptr.jump(vx, vy)
        n = handled(win)
        ptr.send("down", "sleep 120", "up", "sleep 300")
        await_input(win, n, "the click on the VCS tab", pointer=(vx, vy))
        await_geom(win, "the VCS tab active",
                   lambda g: node_of(g, "vcs")["panes"][node_of(g, "vcs")["active"]] == "vcs")
        # Compare active/inactive tabs with the same focus as `base`: the
        # editor owns the focus while the Files/VCS stack stays unfocused.
        g = win.geom()
        eb = node_of(g, "editor")["body"]
        ex, ey = eb[0] + eb[2] - 40, eb[1] + eb[3] - 40
        ptr.jump(ex, ey)
        n = handled(win)
        ptr.send("down", "sleep 120", "up", "sleep 300")
        await_input(win, n, "the click on the editor's body", pointer=(ex, ey))
        g = win.geom()
        editor_rect = node_of(g, "editor")["rect"]
        # The focus has no field in the geometry report, so it is read where
        # the record reads it, off the frame: settled frames until the ring
        # is the editor's, within the same generous ceiling.
        deadline = time.time() + 60.0
        while True:
            steps["vcs"] = settle("vcs")
            focus = ring_box(read_ppm(os.path.join(OUT, "vcs.ppm")), FOCUS_RING)
            if focus == editor_rect or time.time() >= deadline:
                break
            time.sleep(POLL_S)
        shutil.copy(win.geometry, os.path.join(OUT, "a-final.geometry.json"))
        g = win.geom()
        vcs = node_of(g, "vcs")
        if vcs["panes"][vcs["active"]] != "vcs":
            raise RuntimeError("PLAT-47: the VCS sample needs its VCS tab active")
        if focus != editor_rect:
            raise RuntimeError(
                f"PLAT-47: the VCS sample needs Editor focus: {focus} != {editor_rect}")
        # --- the VCS pane refreshes on its own, as the desktop's does: a file
        # written by ANOTHER program, no input to the window, one refresh
        # interval (5 s, `vcs_vm.VCSRefreshIntervalMs`) and a margin.
        # Each refresh that redraws the pane traces `vcs refreshed working=N`,
        # N the working tree's rows. The refresh this step is about is the one
        # that shows one row MORE than before the write: a read that was already
        # in flight when the file was written (the pane's first read, or the
        # re-read its newly measured history list asks for when the VCS tab is
        # activated) redraws the pane too, and under load such a read landed
        # after the write and was taken for it -- the capture then showed
        # "Working Tree (3)", no late.txt and no changed pixel (2026-11-23 two
        # runs of five, 2026-11-24 run 1 of five, 50 stress-ng workers).
        def vcs_counts():
            with open(os.path.join(OUT, "a.run.log")) as f:
                return [int(l.rsplit("=", 1)[1]) for l in f.read().splitlines()
                        if l.startswith("gesture vcs refreshed working=")]
        deadline = time.time() + 120.0
        while not vcs_counts():
            if time.time() > deadline:
                raise RuntimeError("PLAT-47: the VCS pane's first read was never "
                                   "applied (no 'gesture vcs refreshed' within 120s)")
            time.sleep(0.25)
        before = vcs_counts()
        with open(os.path.join(OUT, "vcs-refresh.before"), "w") as f:
            json.dump({"refreshes": len(before), "working": before[-1]}, f)
        with open(os.path.join(repo, "late.txt"), "w") as f:
            f.write("written while the window was open\n")
        # Not a fixed sleep: under load one refresh interval and a margin did
        # not see the refresh applied. Wait for the window to trace the refresh
        # that lists the new file, then for a frame drawn after it.
        deadline = time.time() + 120.0
        while time.time() < deadline:
            if before[-1] + 1 in vcs_counts()[len(before):]:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("PLAT-47: the VCS pane traced no refresh listing "
                               f"{before[-1] + 1} working-tree rows within 120s of a "
                               "file written into its repository")
        drawn_after_change(win, "the VCS refresh")
        steps["vcs-refresh"] = settle("vcs-refresh")
        # --- a docked pane stays reachable: dock the Variables pane with its
        # tab's pin icon (`.lm_pin_tab`, the desktop's way: GoldenLayout docks
        # nothing on a drop since PLAT-51, and a pin docks to the footer),
        # rest the pointer on its footer label to reveal it, Esc to hide it.
        g = win.geom()
        state = node_of(g, "state")
        tab = state["tabs"][state["panes"].index("state")]
        # The pin's box as `window_geometry` places it in a tab
        # (`x + w - 36`, `y + 5`, `TabPinPx` square).
        ptr.jump(tab[0] + tab[2] - 36 + 7, tab[1] + 5 + 7)
        ptr.send("down", "sleep 120", "up", "sleep 300")
        n = handled(win)
        ptr.jump(FRAME_W // 2, FRAME_H // 3)
        await_geom(win, "the Variables pane docked to a strip by its pin",
                   lambda g: any(sl.get("pane") == "state" for st in g.get("strips", [])
                                 for sl in st.get("slots", [])))
        await_input(win, n, "the pointer moved off the pin",
                    pointer=(FRAME_W // 2, FRAME_H // 3))
        steps["dock-committed"] = settle("dock-committed")
        shutil.copy(win.geometry, os.path.join(OUT, "a-dock.geometry.json"))
        g = win.geom()
        slot = next((sl["rect"] for st in g.get("strips", [])
                     for sl in st["slots"] if sl["pane"] == "state"), None)
        if slot is not None:
            # The pointer ends inside the overlay, off the label (whose hover
            # label, PLAT-48, is not the reveal's to compare).
            hover_reveal(win, ptr, slot)
            steps["dock-revealed"] = settle("dock-revealed")
            shutil.copy(win.geometry, os.path.join(OUT, "a-revealed.geometry.json"))
            n = handled(win)
            key("Escape")
            ptr.jump(4, FRAME_H // 2)
            await_input(win, n, "Esc over the revealed pane, then the pointer away",
                        pointer=(4, FRAME_H // 2), revealing=False)
            steps["dock-dismissed"] = settle("dock-dismissed")
        else:
            steps["dock-revealed"] = False
            steps["dock-dismissed"] = False
        with open(os.path.join(OUT, "a.pointers.json"), "w") as f:
            json.dump(pointers, f)
    finally:
        ptr.close()
        win.close()

    # ---------------- session B: call_pages, the wheel -----------------------
    win = Window("b", PAGES, OUT)
    ptr = Pointer()
    try:
        steps["pages-base"] = settle("pages-base")
        g = win.geom()
        body = node_of(g, "calltrace")["body"]
        bx, by = centre(body)
        ptr.jump(bx, by)
        # Turn the wheel until the pane shows the trace's last row, a burst at
        # a time. The pane traces `calltrace top=T rows=R total=N`, so the end
        # is T + R >= N, not a guess from the top standing still. Under load a
        # burst moved the pane one section (9 rows), and 40 bursts stopped at
        # top 288 of 603 (2026-11-24, run 4 of five, 50 stress-ng workers).
        # The cap is a time bound now, and a pane that stops moving short of
        # the end for five bursts in a row ends the turning too (the record
        # then shows where it stopped).
        last = None
        unchanged = 0
        wheel_deadline = time.time() + 1800.0
        while time.time() < wheel_deadline:
            # A one-pixel motion and back over the body before each burst.
            # Under CPU load, sway delivered NONE of a burst's axis events to
            # the window unless the pointer had just moved over it: the
            # virtual pointer sent all 80 `wheel 3` of a probe and sway
            # acknowledged every round trip in milliseconds, yet the window's
            # client received 0, 38, 40 or 70 of them (50 stress-ng workers on
            # its CPUs); with this motion before each burst it received 80 of
            # 80, twice, and handled every one (codetracer-pm issue
            # 2026-11-25-headless-sway-drops-wheel-events-without-a-fresh-
            # pointer-motion-under-load.md).
            ptr.send(f"abs {bx + 1} {by}", "sleep 30", f"abs {bx} {by}", "sleep 30")
            for _ in range(10):
                ptr.send("wheel 3", "sleep 30")
            ptr.send("sleep 400")
            time.sleep(1.5)
            # The burst HANDLED (the count stops moving) and a frame drawn
            # after it, before the top is compared: a window still working
            # through the burst under load showed the same top twice and
            # ended the turning early (`endText` not the trace's last call).
            # "Still" is two seconds without a handled event: under load the
            # window can pause between a burst's queued events for longer
            # than half a second (load loop run #2: the turning ended a
            # page short).
            settled_at = time.time() + 60.0
            n = handled(win)
            still_since = time.time()
            while time.time() < settled_at:
                time.sleep(0.25)
                m = handled(win)
                if m != n:
                    n = m
                    still_since = time.time()
                elif time.time() - still_since >= 2.0:
                    break
            drawn_after_change(win, "the wheel burst")
            tops = [l for l in open(os.path.join(OUT, "b.run.log")).read().splitlines()
                    if l.startswith("gesture calltrace top=")]
            top = tops[-1] if tops else None
            if top is not None:
                f = dict(kv.split("=", 1) for kv in top.split()[2:])
                if int(f["top"]) + int(f["rows"]) >= int(f["total"]):
                    break
            if top is not None and top == last:
                unchanged += 1
                if unchanged >= 5:
                    break
            else:
                unchanged = 0
            last = top
        steps["pages-end"] = settle("pages-end")
    finally:
        ptr.close()
        win.close()

    with open(os.path.join(OUT, "manifest.json"), "w") as f:
        json.dump(steps, f, indent=1)
    failed = [k for k, v in steps.items() if not v]
    print("plat47-gpui-window: " + ("OK" if not failed else "UNSETTLED " + ",".join(failed)))
    return 0 if not failed else 1


# ---------------------------------------------------------------------------
# record
# ---------------------------------------------------------------------------

def hexrgb(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def near(a, b, tol=6):
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def body_top():
    """The first pixel row below the top bar's band (the window's geometry):
    the focus ring is searched only there. Since PLAT-50 the band is the
    window's own ground (#1b1b1b), and the transport icons' antialiased
    edges on it include pixels of exactly the outline colour, which a
    whole-frame search took for the ring."""
    try:
        with open(os.path.join(OUT, "a-base.geometry.json")) as f:
            band = json.load(f)["topBar"]["band"]
        return band[1] + band[3]
    except (OSError, ValueError, KeyError, IndexError, TypeError):
        return 0


def ring_box(frame, colour, min_run=200):
    """THE FOCUS OUTLINE, found by its shape: since 2026-10-17 it is an
    overlay with rounded corners (6 px, `TabRadiusPx`) drawn over the
    focused pane's box, and the band's icons and the panes' search fields
    hold stray pixels of the same colour, so a bounding box of every pixel
    of the colour is not the ring. Its sides are: the outermost two columns
    holding a long vertical run of the colour (below the top bar), and the
    first and last rows covered along their whole width between them.
    None when there is no outline."""
    w, h, _ = frame
    top = body_top()
    cols = [x for x in range(w)
            if sum(1 for y in range(top, h) if px(frame, x, y) == colour) > min_run]
    if len(cols) < 2:
        return None
    x0, x1 = cols[0], cols[-1]
    span = range(x0 + RING_CORNER, x1 - RING_CORNER + 1)
    rows = [y for y in range(top, h)
            if all(px(frame, x, y) == colour for x in span)]
    if not rows:
        return None
    return [x0, rows[0], x1 - x0 + 1, rows[-1] - rows[0] + 1]


def ring_closed(frame, r, colour):
    """Every pixel of the rectangle's 1px perimeter is `colour` (its rounded
    corners left out), and the pixels one inside it are not (a 1px ring,
    closed on all four sides). The TOP side's inside is the focused pane's
    strip, whose ground is the focus colour too (PLAT-51): it is measured,
    and the test says what it must be."""
    x, y, w, h = r
    c = RING_CORNER
    sides = {
        "top": [(i, y) for i in range(x + c, x + w - c)],
        "bottom": [(i, y + h - 1) for i in range(x + c, x + w - c)],
        "left": [(x, j) for j in range(y + c, y + h - c)],
        "right": [(x + w - 1, j) for j in range(y + c, y + h - c)],
    }
    inner = {
        "top": [(i, y + 1) for i in range(x + c, x + w - c)],
        "bottom": [(i, y + h - 2) for i in range(x + c, x + w - c)],
        "left": [(x + 1, j) for j in range(y + c, y + h - c)],
        "right": [(x + w - 2, j) for j in range(y + c, y + h - c)],
    }
    out = {}
    for s in sides:
        on = sum(1 for p in sides[s] if px(frame, *p) == colour)
        inside = sum(1 for p in inner[s] if px(frame, *p) == colour)
        out[s] = {"ring": on, "of": len(sides[s]), "inside": inside}
    return out


def changed_bbox(a, b, exclude=None):
    w, h, ra = a
    _, _, rb = b
    x0 = y0 = 10 ** 9
    x1 = y1 = -1
    count = 0
    for y in range(h):
        row = y * w * 3
        if ra[row:row + w * 3] == rb[row:row + w * 3]:
            continue
        for x in range(w):
            i = row + x * 3
            if ra[i:i + 3] != rb[i:i + 3]:
                if exclude and exclude[0] <= x < exclude[0] + exclude[2] and \
                        exclude[1] <= y < exclude[1] + exclude[3]:
                    continue
                count += 1
                x0, y0, x1, y1 = min(x0, x), min(y0, y), max(x1, x), max(y1, y)
    if x1 < 0:
        return None, 0
    return [x0, y0, x1 - x0 + 1, y1 - y0 + 1], count


def changed_regions(a, b, gap=2):
    """The changed pixels of `a` -> `b` as separate regions: one box per
    connected group (pixels within `gap` of each other join), largest first.
    A single bounding box merges two unrelated changes — the vertical thumb at
    the editor's right edge and the horizontal band at its bottom — into one
    box the size of the editor, which says nothing about either."""
    w, h, ra = a
    _, _, rb = b
    pts = set()
    for y in range(h):
        row = y * w * 3
        if ra[row:row + w * 3] == rb[row:row + w * 3]:
            continue
        for x in range(w):
            i = row + x * 3
            if ra[i:i + 3] != rb[i:i + 3]:
                pts.add((x, y))
    regions = []
    while pts:
        seed = pts.pop()
        stack = [seed]
        x0 = x1 = seed[0]
        y0 = y1 = seed[1]
        n = 1
        while stack:
            cx, cy = stack.pop()
            for dx in range(-gap, gap + 1):
                for dy in range(-gap, gap + 1):
                    q = (cx + dx, cy + dy)
                    if q in pts:
                        pts.discard(q)
                        stack.append(q)
                        n += 1
                        x0, x1 = min(x0, q[0]), max(x1, q[0])
                        y0, y1 = min(y0, q[1]), max(y1, q[1])
        regions.append({"box": [x0, y0, x1 - x0 + 1, y1 - y0 + 1], "pixels": n})
    regions.sort(key=lambda r: -r["pixels"])
    return regions


def colour_count(frame, rect, colour, tol=6):
    x, y, w, h = rect
    n = 0
    for j in range(y, y + h):
        for i in range(x, x + w):
            if near(px(frame, i, j), colour, tol):
                n += 1
    return n


def lum(c):
    return 0.299 * c[0] + 0.587 * c[1] + 0.114 * c[2]


def stem_width(frame, rect, fg, bg):
    """The mean horizontal run of INK across a label's rows: ink is a pixel
    past the midpoint between the label's colour and its ground. A bold face
    has wider stems."""
    mid = (lum(fg) + lum(bg)) / 2
    runs = []
    x, y, w, h = rect
    for j in range(y, y + h):
        run = 0
        for i in range(x, x + w):
            if lum(px(frame, i, j)) > mid:
                run += 1
            elif run:
                runs.append(run)
                run = 0
        if run:
            runs.append(run)
    return (sum(runs) / len(runs)) if runs else 0.0, len(runs)


def ocr(path, rect, name):
    x, y, w, h = rect
    frame = read_ppm(path)
    fw, _, raster = frame
    crop = os.path.join(OUT, name + ".crop.ppm")
    with open(crop, "wb") as f:
        f.write(f"P6\n{w} {h}\n255\n".encode())
        for j in range(y, y + h):
            f.write(raster[(j * fw + x) * 3:(j * fw + x + w) * 3])
    # Upscaled 2x for the OCR engine, as PLAT-39's reader does — in grey,
    # INVERTED (dark text on a light ground) and SMOOTHLY (each new pixel the
    # mean of its neighbours): with plain pixel replication tesseract reads
    # the design system's Space Grotesk "4" as a "d" (`plat47-vcs` came out
    # `platd7-vcs` on every capture of 2026-10-17).
    big = os.path.join(OUT, name + ".big.pgm")
    grey = [255 - int(0.299 * raster[(j * fw + i) * 3] +
                      0.587 * raster[(j * fw + i) * 3 + 1] +
                      0.114 * raster[(j * fw + i) * 3 + 2])
            for j in range(y, y + h) for i in range(x, x + w)]

    def g(i, j):
        return grey[min(j, h - 1) * w + min(i, w - 1)]
    out = bytearray()
    for j in range(2 * h):
        for i in range(2 * w):
            a, b = i // 2, j // 2
            di, dj = i % 2, j % 2
            out.append((g(a, b) + g(a + di, b) + g(a, b + dj) + g(a + di, b + dj)) // 4)
    with open(big, "wb") as f:
        f.write(b"P5\n%d %d\n255\n" % (2 * w, 2 * h) + bytes(out))
    res = subprocess.run(["tesseract", big, "-", "--psm", "6"], capture_output=True, text=True)
    return res.stdout


def record():
    manifest = json.load(open(os.path.join(OUT, "manifest.json")))
    # Required provenance travels with the frames. A missing context requires
    # a new capture, rather than guessing from the host measuring the pixels.
    context = json.load(open(os.path.join(OUT, "capture-context.json")))
    desk = json.load(open(os.path.join(ROOT, "src", "tests", "visual", "answers",
                                       "plat47-desktop-parity.electron.json")))
    ed = desk["editor"]
    frames = {k: read_ppm(os.path.join(OUT, k + ".ppm")) for k in manifest if manifest[k]}
    out = {
        "_comment": [
            "PLAT-47 part B — the GPUI window, read from its own pixels.",
            "Captured by `just plat47-gpui-window` (headless sway, a virtual",
            "pointer device, wtype) and measured by `just plat47-gpui-window-record`",
            "(ci/test/plat47_gpui_window.py). Asserted by",
            "src/frontend/gpui/tests/test_plat47_gpui_window.nim.",
        ],
        "captureContext": context,
        "frame": [FRAME_W, FRAME_H],
        "settled": manifest,
    }

    # ---- B2 + B1: the first screen ----------------------------------------
    base = frames["base"]
    ring = ring_box(base, FOCUS_RING)
    ga0 = json.load(open(os.path.join(OUT, "a-base.geometry.json")))
    ed_node = next(n for n in ga0["nodes"] if n["kind"] == "tabs" and "editor" in n["panes"])
    out["focusRing"] = {
        "bbox": ring,
        "sides": ring_closed(base, ring, FOCUS_RING) if ring else None,
        # Before the first press no pane is outlined (the overlay is shown
        # after the first press, as the desktop's).
        "pristine": ring_box(frames["pristine"], FOCUS_RING),
        # The pane the window says it drew there, for the test to compare
        # the pixels' box with (an AIM, not a verdict).
        "editorRect": ed_node["rect"],
        # The focused strip's ground, one row inside the top side.
        "stripGround": "#%02x%02x%02x" % px(base, ring[0] + ring[2] // 2, ring[1] + 1)
                       if ring else None,
    }
    # The editor's box is the ring (an overlay on the pane's own edge); its
    # body is inside the 1px outline.
    body = [ring[0] + 1, ring[1] + 1, ring[2] - 2, ring[3] - 2]
    ground = hexrgb(ed["background"])
    # A glyph's pixels are its colour blended toward the ground by coverage,
    # so a pixel is counted for a class when it lies on the line from the
    # ground to the class's desktop colour, at least 70% of the way along
    # (antialiased edges excluded), within 6 of the line.
    fg_classes = ("keyword", "string", "comment", "identifier", "delimiter",
                  "lineNumber", "activeLineNumber")
    counts = {c: 0 for c in fg_classes}
    others = {"oldBand4f4f4f": 0, "indentGuide4f4f4f": 0, "chromePaneFill": 0}
    x, y, w, h = body
    for j in range(y, y + h):
        n4f = sum(1 for i in range(x, x + w) if px(base, i, j) == INDENT_GUIDE)
        # The old execution band was a whole ROW of 4f: a row more than a
        # third covered is a band. A guide is a 1 px column.
        if n4f > w // 3:
            others["oldBand4f4f4f"] += n4f
        for i in range(x, x + w):
            p = px(base, i, j)
            if p == ground:
                continue
            if p == INDENT_GUIDE and px(base, i - 1, j) != INDENT_GUIDE and \
                    px(base, i + 1, j) != INDENT_GUIDE and \
                    (px(base, i, j - 1) == INDENT_GUIDE or px(base, i, j + 1) == INDENT_GUIDE):
                others["indentGuide4f4f4f"] += 1
            if p == (0x1b, 0x22, 0x2c):
                others["chromePaneFill"] += 1
            for cls in fg_classes:
                c = hexrgb(ed[cls])
                v = [c[k] - ground[k] for k in range(3)]
                d = [p[k] - ground[k] for k in range(3)]
                vv = sum(e * e for e in v)
                t = sum(v[k] * d[k] for k in range(3)) / vv
                r = sum((d[k] - t * v[k]) ** 2 for k in range(3)) ** 0.5
                if 0.7 <= t <= 1.05 and r < 6:
                    counts[cls] += 1
    counts["ground"] = colour_count(base, body, ground, tol=0)
    counts.update(others)
    out["editor"] = {"body": body, "pixelsByDesktopColour": counts,
                     "desktop": {k: ed[k] for k in ed}}
    # The execution band: the rows carrying the band colour, where on the
    # row it starts and ends, and where the gutter's line numbers end on the
    # same rows. Monaco's band runs from the code column to the editor's
    # right edge and is not under the line numbers.
    band = hexrgb(ed["executionLine"])
    active_no = hexrgb(ed["activeLineNumber"])
    rows = []
    for y in range(body[1], body[1] + body[3]):
        n = sum(1 for x in range(body[0], body[0] + body[2]) if px(base, x, y) == band)
        if n > body[2] // 3:
            rows.append(y)
    out["band"] = {"rows": [rows[0], rows[-1]] if rows else None}
    # The editor's vertical scrubber (M73), as the WINDOW says it placed it
    # (`main.editorVScrollbarGeometry`) — an aim, like every geometry read
    # here: what is under it is read from the pixels below. Since
    # Scrollbar-Scrubbers.md §4.1 the scrubber is an overlay: the band runs
    # under it to the editor's right edge, and a shown thumb is composited
    # over the band, so the band's own colour ends at the scrubber's left
    # edge on a row the thumb covers.
    vbar = ga0.get("editorVScrollbar")
    if rows:
        # The row the band's extent is read on: the band's middle, unless the
        # window says the scrubber's current-position mark (§3.5) or a
        # rounded end of its thumb lies on that row — those pixels are
        # neither the band nor the thumb over it — then the band row nearest
        # the middle that is clear of both. Chosen from the geometry alone,
        # never from what the pixels there are.
        def clear(yy):
            if not vbar:
                return True
            mark = vbar["mark"]
            if mark and mark[1] <= yy < mark[1] + mark[3]:
                return False
            t, r = vbar["thumb"], vbar["thumbRadius"]
            on_thumb = t[1] <= yy < t[1] + t[3]
            straight = t[1] + r <= yy < t[1] + t[3] - r
            return straight or not on_thumb
        mid = (rows[0] + rows[-1]) // 2
        y = min((yy for yy in range(rows[0], rows[-1] + 1) if clear(yy)),
                key=lambda yy: abs(yy - mid), default=mid)
        xs = [x for x in range(body[0], body[0] + body[2]) if px(base, x, y) == band]
        # The active line's number, in the editor's gutter (`leaves
        # .EditorGutterPx`, 110 px — Monaco's line-number lanes): the code on
        # the band's row is in colours of its own, a string's near the
        # number's grey.
        numbers = [x for x in range(body[0], min(body[0] + EDITOR_GUTTER, body[0] + body[2]))
                   for yy in range(rows[0], rows[-1] + 1)
                   if near(px(base, x, yy), active_no, 24)]
        out["band"].update({
            "startX": xs[0], "endX": xs[-1],
            "activeNumberMaxX": max(numbers) if numbers else None,
            # The gutter's GROUND on the band's row: its most common colour
            # left of the band (PLAT-51 draws the desktop's arrow mark in the
            # gutter's first cell, so a single sampled pixel there is the mark).
            "gutterAtBandRow": "#%02x%02x%02x" % Counter(
                px(base, x, y) for x in range(body[0], xs[0])).most_common(1)[0][0],
            "afterBandAtRow": "#%02x%02x%02x" % px(base, xs[-1] + 1, y),
            "bodyLeft": body[0], "bodyRight": body[0] + body[2] - 1,
            "row": y,
            # The scrubber as the window placed it, for the test to derive
            # where the band's own colour must end (null: the file fits).
            "vscrollbar": vbar,
            # Every pixel of the measured row from the band's last pixel on
            # to the body's right edge: a band that runs under the scrubber
            # reads the thumb over the band there, one that stopped at it
            # reads the thumb over the editor's ground.
            "afterBandRun": ["#%02x%02x%02x" % px(base, x, y)
                             for x in range(xs[-1] + 1, body[0] + body[2])],
        })

    # Tabs: the SAME label drawn active and inactive — the Files stack's
    # "Files" and "VCS", before and after the click that activates VCS (the
    # `vcs` frame) — so a weight difference is not a difference of letters.
    # Ink mass: every pixel's share of the way from the strip's ground to the
    # label's own brightest pixel, summed; a bold face lays down more ink.
    ga = json.load(open(os.path.join(OUT, "a-base.geometry.json")))
    stack = next(n for n in ga["nodes"] if n["kind"] == "tabs" and "vcs" in n["panes"])
    vcs_frame = frames["vcs"]

    def ink(frame, rect):
        x, y, w, h = rect
        hist = {}
        bright = (0, 0, 0)
        for j in range(y, y + h):
            for i in range(x, x + w):
                c = px(frame, i, j)
                hist[c] = hist.get(c, 0) + 1
                if lum(c) > lum(bright):
                    bright = c
        ground_c = max(hist, key=hist.get)
        lb, lf = lum(ground_c), lum(bright)
        mass = 0.0
        for j in range(y, y + h):
            for i in range(x, x + w):
                if lf > lb:
                    mass += max(0.0, min(1.0, (lum(px(frame, i, j)) - lb) / (lf - lb)))
        return {"mass": round(mass, 1), "ink": "#%02x%02x%02x" % bright,
                "ground": "#%02x%02x%02x" % ground_c}

    # Since 2026-10-17 the desktop tells the active tab by its TITLE colour
    # (#c8c8c8 against the disabled tier) and by the tab running on down into
    # its pane's body (`.lm_active`'s bridge), not by weight: each tab's
    # title area (left of its pin and close icons) is read for the desktop's
    # two title colours, and the strip's last rows under the tab's middle for
    # the bridge.
    strip50 = json.load(open(os.path.join(ROOT, "src", "tests", "visual", "answers",
                                          "plat50-desktop.electron.json")))["chrome"]["strip"]
    act_t, inact_t = hexrgb(strip50["activeTitle"]), hexrgb(strip50["inactiveTitle"])

    def tab_look(frame, r, strip):
        title = [r[0] + 8, r[1], max(1, r[2] - 8 - 40), r[3]]
        # The title's ink: its brightest pixel (a glyph's full-coverage
        # pixels are exactly its colour).
        bright = max((px(frame, i, j) for j in range(title[1], title[1] + title[3])
                      for i in range(title[0], title[0] + title[2])), key=lum)
        # The ground the tab's label row is painted on: the commonest colour
        # of the row inside its rounded corners (the title and its icons are
        # a minority of it). The selected tab has a ground of its own there
        # (the user's PLAT-49 direction, `chrome.tabStyle`); the others are
        # the desktop's panel-coloured chips.
        hist = {}
        for j in range(r[1] + 2, r[1] + r[3] - 2):
            for i in range(r[0] + 6, r[0] + r[2] - 6):
                c = px(frame, i, j)
                hist[c] = hist.get(c, 0) + 1
        return {"titleInk": "#%02x%02x%02x" % bright,
                "activeTitlePixels": colour_count(frame, title, act_t, tol=0),
                "inactiveTitlePixels": colour_count(frame, title, inact_t, tol=0),
                "labelGround": "#%02x%02x%02x" % max(hist, key=hist.get),
                "bridge": "#%02x%02x%02x" % px(frame, r[0] + r[2] // 2,
                                                strip[1] + strip[3] - 2)}

    tabs = {}
    for pane in ("fileTree", "vcs"):
        r = stack["tabs"][stack["panes"].index(pane)]
        tabs[pane] = {"rect": r, "base": tab_look(base, r, stack["strip"]),
                      "vcs": tab_look(vcs_frame, r, stack["strip"]),
                      "bodyGround": "#%02x%02x%02x" % px(base, stack["body"][0] + 2,
                                                         stack["body"][1] + stack["body"][3] - 4)}
    out["tabs"] = tabs

    # ---- deliverable 5: the divider --------------------------------------
    def left_of_ring(frame):
        r = ring_box(frame, FOCUS_RING)
        return r[0] if r else None
    out["resize"] = {
        "baseRingLeft": left_of_ring(base),
        "liveRingLeft": left_of_ring(frames["resize-live"]),
        "doneRingLeft": left_of_ring(frames["resize-done"]),
        "pressBodyRingLeft": left_of_ring(frames["press-body"]),
        "pressBodyChanged": changed_bbox(frames["resize-done"], frames["press-body"])[1],
        # PLAT-51: a press on the read-only editor's text places its CARET —
        # what changed, as a box (a caret is a bar one cell wide).
        "pressBodyChangedBox": changed_bbox(frames["resize-done"], frames["press-body"])[0],
        # ...and each separate change, so the caret, and the scrollbars the
        # pointer's arrival over the editor reveals, are judged one by one.
        "pressBodyChangedRegions": changed_regions(frames["resize-done"],
                                                   frames["press-body"]),
    }
    saved = os.path.join(OUT, "a-state", "gpui-layout.json")
    out["resize"]["savedLayout"] = json.load(open(saved)) if os.path.exists(saved) else None

    # ---- deliverable 6: the drop indication -------------------------------
    pointers = json.load(open(os.path.join(OUT, "a.pointers.json")))
    db = frames["drop-base"]
    dl = frames["drop-lifted"]
    # PLAT-51: the drag LIFTS the pane out and the window is laid out again
    # without it, so a drop's tint is the change against the LIFTED frame
    # (nothing indicated, the ghost off the frame), and the editor's box is
    # the lifted arrangement's: the outline before the lift is the editor's
    # (`drop-base`), and in the lifted frame the editor is where the window's
    # lifted geometry put it.
    dring = ring_box(db, FOCUS_RING)
    gl = json.load(open(os.path.join(OUT, "a-lift.geometry.json")))
    lifted = {n["panes"][0]: n for n in gl["nodes"] if n["kind"] == "tabs"}
    drops = {"editorBox": dring, "liftedEditorRect": lifted["editor"]["rect"],
             "liftedPanes": sorted(p for n in gl["nodes"] if n["kind"] == "tabs"
                                   for p in n["panes"]),
             "liftedRing": ring_box(dl, FOCUS_RING),
             "liftedChangedPixels": changed_bbox(db, dl)[1],
             "liftedInner": gl["inner"],
             "liftedRects": {n["panes"][0]: {"rect": n["rect"], "strip": n["strip"]}
                             for n in gl["nodes"] if n["kind"] == "tabs"},
             "pointers": pointers}
    action = None
    for name in ("drop-split", "drop-whole", "drop-slot", "drop-dock"):
        f = frames[name]
        px_, py_ = pointers[name]
        # The ghost label: drawn at the pointer + 12, excluded from the tint.
        ghost = [px_ + 12, py_ + 12, 160, 32]
        bbox, count = changed_bbox(dl, f, exclude=ghost)
        ghost_changed = changed_bbox(dl, f)[1] - count
        drops[name] = {"tintBBox": bbox, "changedPixels": count,
                       "ghostChangedPixels": ghost_changed,
                       "ghostCentre": list(px(f, px_ + 60, py_ + 12 + 15))}
    # `Esc` restores the window as the press left it (the press focused the
    # Variables pane; the drag is what is cancelled), and a release after it
    # does nothing.
    dp = frames["drop-pressed"]
    drops["pressFocusChangedPixels"] = changed_bbox(db, dp)[1]
    drops["cancelChangedPixels"] = changed_bbox(dp, frames["drop-cancel"])[1]
    drops["releasedChangedPixels"] = changed_bbox(dp, frames["drop-released"])[1]
    # The dropped pane is focused after the drop: its outline is its box.
    cring = ring_box(frames["drop-commit"], FOCUS_RING)
    drops["commitRing"] = cring
    gf = json.load(open(os.path.join(OUT, "a-final.geometry.json")))
    # The committed arrangement, read from the pixels: the editor's box and
    # whatever now sits to its right in its old extent.
    drops["commitArrangement"] = [{"panes": n["panes"], "rect": n["rect"]}
                                  for n in gf["nodes"] if n["kind"] == "tabs"]
    out["drop"] = drops

    # ---- deliverable 4: the VCS pane, OCR'd --------------------------------
    files = next(n for n in gf["nodes"] if n["kind"] == "tabs" and "vcs" in n["panes"])
    out["vcs"] = {"text": ocr(os.path.join(OUT, "vcs.ppm"), files["body"], "vcs"),
                  "active": files["panes"][files["active"]]}

    # ---- deliverable 4: the pane refreshed itself --------------------------
    log_a = open(os.path.join(OUT, "a.run.log")).read().splitlines()
    out["vcsRefresh"] = {
        "text": ocr(os.path.join(OUT, "vcs-refresh.ppm"), files["body"], "vcs-refresh"),
        # The redraws the write caused: refreshes after it that list the new
        # row count (a re-read in flight across the write is not one of them).
        "refreshes": (lambda b: sum(
            1 for l in log_a[:] if l.startswith("gesture vcs refreshed working=")
            and int(l.rsplit("=", 1)[1]) == b["working"] + 1))(
            json.load(open(os.path.join(OUT, "vcs-refresh.before")))),
        "changedPixels": changed_bbox(frames["vcs"], frames["vcs-refresh"])[1],
        "changedBBox": changed_bbox(frames["vcs"], frames["vcs-refresh"])[0],
        "paneBody": files["body"],
    }

    # ---- a docked pane: its strip, its reveal, Esc ------------------------
    gd = json.load(open(os.path.join(OUT, "a-dock.geometry.json")))
    dock = {"strips": gd.get("strips", []),
            "treePanes": sorted(p for n in gd["nodes"] if n["kind"] == "tabs"
                                for p in n["panes"])}
    # The strip holding the docked State label (the footer since the pin
    # docks there), measured over that label's own box.
    holder = next(((st, sl) for st in gd.get("strips", [])
                   for sl in st["slots"] if sl["pane"] == "state"), None)
    if holder:
        st, slot = holder
        dock["edge"] = st["edge"]
        sr = slot["rect"]
        fc = frames["dock-committed"]
        # The strip is drawn: its label's ink on the strip's ground.
        hist = {}
        for j in range(sr[1], sr[1] + sr[3]):
            for i in range(sr[0], sr[0] + sr[2]):
                c = px(fc, i, j)
                hist[c] = hist.get(c, 0) + 1
        ground_c = max(hist, key=hist.get)
        dock["stripGround"] = "#%02x%02x%02x" % ground_c
        dock["stripInk"] = sum(v for c, v in hist.items()
                               if abs(lum(c) - lum(ground_c)) > 40)
        # The label itself.
        sl = slot["rect"]
        dock["slotText"] = ocr(os.path.join(OUT, "dock-committed.ppm"),
                               [sl[0] - 4, sl[1], sl[2] + 8, sl[3]], "dock-slot")
        saved = os.path.join(OUT, "a-state", "gpui-layout.json")
        dock["savedLayout"] = json.load(open(saved)) if os.path.exists(saved) else None
    if frames.get("dock-revealed") is not None:
        gr = json.load(open(os.path.join(OUT, "a-revealed.geometry.json")))
        rr = gr["revealed"]["rect"] if gr.get("revealed") else None
        dock["revealed"] = gr.get("revealed")
        dock["revealChangedBBox"], dock["revealChangedPixels"] = changed_bbox(
            frames["dock-committed"], frames["dock-revealed"])
        if rr:
            dock["revealText"] = ocr(os.path.join(OUT, "dock-revealed.ppm"),
                                     [rr[0], rr[1], rr[2], min(rr[3], 120)], "dock-reveal")
    if frames.get("dock-dismissed") is not None:
        dock["dismissChangedPixels"] = changed_bbox(
            frames["dock-committed"], frames["dock-dismissed"])[1]
    out["dock"] = dock

    # ---- the editor's rows are full lines: OCR of the first rows -----------
    out["editor"]["text"] = ocr(os.path.join(OUT, "base.ppm"),
                                [body[0], body[1], body[2], min(body[3], 200)],
                                "editor-top")

    # ---- B3: the call trace scrolled to its end ---------------------------
    gb = json.load(open(os.path.join(OUT, "b.geometry.json")))
    ctn = next(n for n in gb["nodes"] if n["kind"] == "tabs" and "calltrace" in n["panes"])
    log = open(os.path.join(OUT, "b.run.log")).read().splitlines()
    loads = [l for l in log if l.startswith("gesture calltrace-section ")]
    tops = [l for l in log if l.startswith("gesture calltrace top=")]
    out["calltrace"] = {
        "baseText": ocr(os.path.join(OUT, "pages-base.ppm"), ctn["body"], "pages-base"),
        "endText": ocr(os.path.join(OUT, "pages-end.ppm"), ctn["body"], "pages-end"),
        "sectionLoads": len(loads) + 1,
        "lastTop": tops[-1] if tops else "",
    }
    with open(RECORD, "w") as f:
        json.dump(out, f, indent=1)
        f.write("\n")
    print("wrote " + RECORD)
    return 0


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "capture":
        sys.exit(capture())
    if mode == "record":
        sys.exit(record())
    sys.exit("usage: plat47_gpui_window.py capture|record")
