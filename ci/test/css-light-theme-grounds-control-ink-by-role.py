#!/usr/bin/env python3
"""css-light-theme-grounds-control-ink-by-role.py — planted controls for the
slider-handle and knock-out-halo entries of ``INK_BY_ROLE`` in
``css-light-theme-grounds.py``.

The shared slider handle (``slider-handle()``, shared_widgets.styl, or its
copy for the native range thumb in frame_viewer.styl) is dark on a light rail
by role, and the selected commit's graph-dot halo is the row's own fill by
role (vcs.styl).  ``INK_BY_ROLE`` exempts each by its EXACT selector.  These
controls hold that the exemption is no wider than the selectors listed:

* the listed handle and halo rules pass;
* a dark ground NEAR them stays red: the track the handle rides on, the
  handle's class under an ancestor the entry does not name, a child of the
  handle, a state of the handle that is not listed, another line of the
  selected row drawn in the row's colour, and the halo rule in a row that is
  not the selected one.

Run by ``css-light-theme-grounds.sh`` before it compiles anything, and alone
with ``python3 -I ci/test/css-light-theme-grounds-control-ink-by-role.py``.
An optional argument names another copy of the check to run the controls
against (to see which of them an older check fails).
"""

import contextlib
import importlib.util
import io
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

BODY = "body { background-color: #e4e2df; }\n"  # the light window ground
DARK = "body { background-color: #1b1b1b; }\n"

ICON = "#353432"  # colors-ui-icon-primary-default, Light: SLIDER_HANDLE_COLOR
ROW = "#4f46e5"  # colors-ui-surface-action-primary, the selected commit row
HANDLE = f"width: 0.625rem; height: 1rem; background: {ICON};"

# The selected row in the dark sheet: the same fill and the same halo, as
# vcs.styl writes them for both modes (`surface/action/primary` is #4f46e5 in
# each), so the halo does not pass as a colour that follows the mode.
DARK_ROW = (f".vcs-commit-header-selected {{ background: {ROW}; }} "
            f".vcs-commit-header-selected .vcs-gc-dot-hollow {{ outline-color: {ROW}; }} "
            f".vcs-commit-header-selected .vcs-gc-dot:not(.vcs-gc-dot-hollow) {{ outline-color: {ROW}; }} "
            f".vcs-commit-header-selected .vcs-gc-line {{ outline-color: {ROW}; }} "
            f".vcs-commit-header-hovered {{ background: {ROW}; }} "
            f".vcs-commit-header-hovered .vcs-gc-dot-hollow {{ outline-color: {ROW}; }}")

# (name, planted light rules, selector, flagged?); the dark sheet is DARK_ROW
CASES = [
    ("the rail the handle rides on is a ground",
     f".isonim-terminal-output .ct-term-track {{ height: 1rem; background: {ICON}; }}",
     ".isonim-terminal-output .ct-term-track", True),
    ("the handle's class under an ancestor the entry does not name",
     f".ct-term-track-thumb {{ {HANDLE} }}",
     ".ct-term-track-thumb", True),
    ("a child of the handle",
     f".video-player-component .ct-vp-track-thumb .ct-vp-track-label {{ {HANDLE} }}",
     ".video-player-component .ct-vp-track-thumb .ct-vp-track-label", True),
    ("a state of the handle that is not listed",
     f".video-player-component .ct-vp-track-thumb:focus-visible {{ {HANDLE} }}",
     ".video-player-component .ct-vp-track-thumb:focus-visible", True),
    ("another line of the selected row in the row's colour",
     f".vcs-commit-header-selected {{ background: {ROW}; }} "
     f".vcs-commit-header-selected .vcs-gc-line {{ outline-color: {ROW}; }}",
     ".vcs-commit-header-selected .vcs-gc-line", True),
    ("the halo rule in a row that is not the selected one",
     f".vcs-commit-header-hovered {{ background: {ROW}; }} "
     f".vcs-commit-header-hovered .vcs-gc-dot-hollow {{ outline-color: {ROW}; }}",
     ".vcs-commit-header-hovered .vcs-gc-dot-hollow", True),
    ("the terminal scrubber's handle",
     f".isonim-terminal-output .ct-term-track-thumb {{ {HANDLE} }}",
     ".isonim-terminal-output .ct-term-track-thumb", False),
    ("the video scrubber's handle under the pointer",
     f".video-player-component .ct-vp-track-wrap:hover .ct-vp-track-thumb {{ {HANDLE} }}",
     ".video-player-component .ct-vp-track-wrap:hover .ct-vp-track-thumb", False),
    ("the frame slider's native handle",
     f".frame-viewer-component .frame-viewer-frame-range::-webkit-slider-thumb {{ {HANDLE} }}",
     ".frame-viewer-component .frame-viewer-frame-range::-webkit-slider-thumb", False),
    ("the selected commit's hollow-dot halo",
     f".vcs-commit-header-selected {{ background: {ROW}; }} "
     f".vcs-commit-header-selected .vcs-gc-dot-hollow {{ outline-color: {ROW}; }}",
     ".vcs-commit-header-selected .vcs-gc-dot-hollow", False),
    ("the selected commit's solid-dot halo",
     f".vcs-commit-header-selected {{ background: {ROW}; }} "
     f".vcs-commit-header-selected .vcs-gc-dot:not(.vcs-gc-dot-hollow) {{ outline-color: {ROW}; }}",
     ".vcs-commit-header-selected .vcs-gc-dot:not(.vcs-gc-dot-hollow)", False),
]


def load_check(path):
    spec = importlib.util.spec_from_file_location("css_light_theme_grounds", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def grade(mod, tokens, light, dark=DARK_ROW):
    """Checks 3 to 5 over a planted light sheet.  The real lists are emptied,
    so only the planted rules can fail."""
    mod.MODE_INDEPENDENT, mod.SITS_ON, mod.UNRENDERED = {}, {}, {}
    failures = []
    light_decls, dark_decls = mod.parse_css(BODY + light), mod.parse_css(DARK + dark)
    with contextlib.redirect_stdout(io.StringIO()):
        mod.check_every_ground(light_decls, dark_decls, tokens, failures, {})
        mod.check_every_foreground(light_decls, dark_decls, tokens, failures, ROOT)
    return failures


def main():
    check = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "css-light-theme-grounds.py"
    mod = load_check(check)
    tokens = mod.load_tokens(ROOT / "src/frontend/styles/generated/design_tokens.nim")
    bad = 0
    for name, rules, selector, flagged in CASES:
        hits = [f for f in grade(mod, tokens, rules) if f"`{selector} {{" in f]
        ok = bool(hits) == flagged
        bad += not ok
        verdict = "flagged" if hits else "passes"
        print(f"  {'ok  ' if ok else 'FAIL'} {verdict:7} {name}: {rules}")
        for f in hits:
            print(f"         {f}")
    print(f"css-light-theme-grounds ink-by-role controls: "
          + ("passed" if not bad else f"FAILED ({bad})"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
