#!/usr/bin/env python3
"""css-light-theme-grounds-control-stale-lists.py — planted controls for the
self-checking lists of ``css-light-theme-grounds.py`` after the media stages
and the editor's gutter changed.

The Video Player's and the Frame Viewer's stages, and the loupe's readout,
paint `surface/base/canvas` and the raised box since D-72 / D-73, so their
MODE_INDEPENDENT and SITS_ON entries were dropped; the editor's gutter is
transparent on purpose, so its GROUNDS entry became a TRANSPARENT_GROUNDS
assertion; the loupe's white ring, which only passed because the stage was
listed, is now listed by role.  The lists stay self-checking, and these
controls hold that they still fire on a planted entry:

* a MODE_INDEPENDENT entry whose rule paints light, or is gone, is reported;
* a SITS_ON entry whose rule is gone, or that changes no verdict, is
  reported;
* an INK_BY_ROLE entry whose rule is gone is reported;
* a gutter that paints a colour, in either sheet, is reported, and so is a
  gutter rule missing from a sheet (something else could then paint it);
* and the real sheet's shapes pass: the stages on the canvas colour, the
  startup box's outline on the panel, the loupe's ring, a transparent gutter.

They run the check's own ``main()`` over planted sheets (every self-check
lives there) and read only the failures that name a planted selector.  Run by
``css-light-theme-grounds.sh`` before it compiles anything, and alone with
``python3 -I ci/test/css-light-theme-grounds-control-stale-lists.py``.  An
optional argument names another copy of the check to run the controls
against (to see which of them an older check fails).
"""

import contextlib
import importlib.util
import io
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

LIGHT = """
body { background-color: #e4e2df; }
.margin-view-overlays div { background-color: transparent; }
.video-player-component { background-color: #efeeec; }
.video-player-component .video-player-stage { background: #e4e2df; }
.frame-viewer-component .frame-viewer-frame-stage { background: #e4e2df; }
.video-player-component .video-player-startup { background: #fbfaf9; color: #262523; outline: 0.0625rem solid #a8a49c; }
.video-player-component .video-player-loupe-canvas { border: 0.125rem solid rgba(255, 255, 255, 0.85); background: #111; }
.probe-still-dark { background: #111111; }
.probe-now-light { background: #e4e2df; }
.probe-reads-anyway { color: #262523; }
"""
DARK = """
body { background-color: #1b1b1b; }
.margin-view-overlays div { background-color: transparent; }
.video-player-component .video-player-startup { outline: 0.0625rem solid #565656; }
"""
GUTTER = ".margin-view-overlays div"


def load_check(path):
    spec = importlib.util.spec_from_file_location("css_light_theme_grounds", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run(check, light, dark, plant):
    """The failure lines of the check's main() over the planted sheets, after
    `plant(mod)` has added its entries to a fresh copy of the module."""
    mod = load_check(check)
    plant(mod)
    with tempfile.TemporaryDirectory() as tmp:
        lp, dp = Path(tmp) / "light.css", Path(tmp) / "dark.css"
        lp.write_text(light, encoding="utf-8")
        dp.write_text(dark, encoding="utf-8")
        argv, sys.argv = sys.argv, ["check", "--repo-root", str(ROOT),
                                    "--light", str(lp), "--dark", str(dp)]
        err = io.StringIO()
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
                mod.main()
        finally:
            sys.argv = argv
    return [l[4:] for l in err.getvalue().splitlines() if l.startswith("  - ")]


def nothing(mod):
    pass


def mode_independent(selector):
    def plant(mod):
        mod.MODE_INDEPENDENT[selector] = "a planted entry"
    return plant


def sits_on(selector, surface):
    def plant(mod):
        mod.SITS_ON[selector] = surface
    return plant


def ink_by_role(selector):
    def plant(mod):
        mod.INK_BY_ROLE[selector] = "a planted entry"
    return plant


# (name, planted lists, light sheet, dark sheet, text a failure must contain,
#  reported?)
CASES = [
    ("a MODE_INDEPENDENT entry whose rule now paints light",
     mode_independent(".probe-now-light"), LIGHT, DARK,
     "MODE_INDEPENDENT lists `.probe-now-light`", True),
    ("a MODE_INDEPENDENT entry whose rule is gone",
     mode_independent(".probe-gone"), LIGHT, DARK,
     "MODE_INDEPENDENT lists `.probe-gone`", True),
    ("a SITS_ON entry whose rule is gone",
     sits_on(".probe-gone", ".video-player-component .video-player-stage"), LIGHT, DARK,
     "SITS_ON lists `.probe-gone`", True),
    ("a SITS_ON entry that changes no verdict",
     sits_on(".probe-reads-anyway", ".video-player-component .video-player-stage"), LIGHT, DARK,
     "SITS_ON lists `.probe-reads-anyway`", True),
    ("an INK_BY_ROLE entry whose rule is gone",
     ink_by_role(".probe-gone"), LIGHT, DARK,
     "INK_BY_ROLE lists `.probe-gone`", True),
    ("a light gutter that paints a colour",
     nothing, LIGHT.replace(f"{GUTTER} {{ background-color: transparent; }}",
                            f"{GUTTER} {{ background-color: #efeeec; }}"), DARK,
     f"light stylesheet paints the editor's gutter, over the panel ground (`{GUTTER}", True),
    ("a dark gutter that paints a colour",
     nothing, LIGHT, DARK.replace(f"{GUTTER} {{ background-color: transparent; }}",
                                  f"{GUTTER} {{ background-color: #282828; }}"),
     f"dark stylesheet paints the editor's gutter, over the panel ground (`{GUTTER}", True),
    ("a gutter rule missing from the light sheet",
     nothing, LIGHT.replace(f"{GUTTER} {{ background-color: transparent; }}\n", ""), DARK,
     f"light stylesheet paints the editor's gutter, over the panel ground (`{GUTTER}", True),
    ("a MODE_INDEPENDENT entry whose rule is still dark",
     mode_independent(".probe-still-dark"), LIGHT, DARK, ".probe-still-dark", False),
    ("the media stages on the canvas colour",
     nothing, LIGHT, DARK, "-stage", False),
    ("the startup box's outline on the panel",
     nothing, LIGHT, DARK, ".video-player-startup", False),
    ("the loupe's white ring, and its entry",
     nothing, LIGHT, DARK, ".video-player-loupe-canvas", False),
    ("a transparent gutter in both sheets",
     nothing, LIGHT, DARK, GUTTER, False),
]


def main():
    check = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "css-light-theme-grounds.py"
    bad = 0
    for name, plant, light, dark, needle, reported in CASES:
        hits = [f for f in run(check, light, dark, plant) if needle in f]
        ok = bool(hits) == reported
        bad += not ok
        verdict = "reported" if hits else "silent"
        print(f"  {'ok  ' if ok else 'FAIL'} {verdict:8} {name}")
        for f in hits:
            print(f"         {f}")
    print(f"css-light-theme-grounds stale-list controls: "
          + ("passed" if not bad else f"FAILED ({bad})"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
