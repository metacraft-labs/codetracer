#!/usr/bin/env python3
"""css-light-theme-grounds-control-icon-states.py — planted controls for how
``css-light-theme-grounds.py`` reads the STATE rules of an icon.

An icon drawn through a mask (or a line drawn by its size) carries its shape
on its base rule; its `:hover`, `:focus-visible`, `.open` or ancestor-`:hover`
rule only recolours it, so ``ink_shaped`` (which reads the exact selector)
graded every such state as a dark ground.  ``ink_state_of`` now takes the
shape from the base rule of the same element.  These controls hold that
EXACT:

* a state of a masked icon, of a masked `::before` and of a 2px line passes,
  in an icon token, and so does an ancestor's `:hover` over the icon;
* a real ground stays red: the button under a masked `::before`, the
  ancestor itself on hover, the same class under an ancestor the ink rule
  does not name, a state that sets its mask to `none`, a state painted in
  no token's Light value, the state of a rule that is not ink at all, a
  sibling drawn under the icon's `:hover`, the hovered container of an ink
  rule whose last compound names no class or id (`.bar span`), and a rule
  whose last compound shares only one class of a two-class ink compound
  (`.big:hover .mark` against `.big.mark`).

Run by ``css-light-theme-grounds.sh`` before it compiles anything, and alone
with ``python3 -I ci/test/css-light-theme-grounds-control-icon-states.py``.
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

MASK = "-webkit-mask-image: url(icon.svg); mask-image: url(icon.svg);"
ICON = "#353432"  # colors-ui-icon-primary-default, Light
CONTRAST = "#1d1c1a"  # colors-ui-border-contrast, Light

# (name, planted light rules, selector, flagged?)
CASES = [
    ("the button under a masked ::before is a ground on hover",
     f".probe-btn::before {{ {MASK} background-color: {ICON}; }} "
     f".probe-btn:hover {{ background-color: {ICON}; }}",
     ".probe-btn:hover", True),
    ("the ancestor itself, on hover, is a ground",
     f".probe-tab .probe-close {{ {MASK} background-color: {ICON}; }} "
     f".probe-tab:hover {{ background-color: {ICON}; }}",
     ".probe-tab:hover", True),
    ("the same class under an ancestor the ink rule does not name",
     f".probe-toolbar .probe-glyph {{ {MASK} background-color: {ICON}; }} "
     f".probe-panel .probe-glyph:hover {{ background-color: {ICON}; }}",
     ".probe-panel .probe-glyph:hover", True),
    ("a state that sets its mask to none paints its box",
     f".probe-chip::before {{ {MASK} background-color: {ICON}; }} "
     f".probe-chip.is-wide:hover::before {{ mask-image: none; -webkit-mask-image: none; "
     f"background-color: {ICON}; }}",
     ".probe-chip.is-wide:hover::before", True),
    ("a state of a masked icon in no token's Light value",
     f".probe-ico {{ {MASK} background-color: {ICON}; }} "
     f".probe-ico.is-hot:hover {{ background-color: #222222; }}",
     ".probe-ico.is-hot:hover", True),
    ("the state of a rule that is no ink at all",
     f".probe-pane {{ width: 10rem; height: 4rem; background-color: #e9e7e4; }} "
     f".probe-pane:hover {{ background-color: {ICON}; }}",
     ".probe-pane:hover", True),
    ("a sibling of a masked icon, under the icon's hover",
     f".probe-close {{ {MASK} background-color: {ICON}; }} "
     f".probe-close:hover + .probe-tip {{ background-color: {ICON}; }}",
     ".probe-close:hover + .probe-tip", True),
    ("the hovered container of an element-only ink rule",
     f".probe-bar span {{ {MASK} background-color: {ICON}; }} "
     f".probe-bar:hover {{ background-color: {ICON}; }}",
     ".probe-bar:hover", True),
    ("a rule sharing only one class of a two-class ink compound",
     f".probe-big.probe-mark {{ {MASK} background-color: {ICON}; }} "
     f".probe-big:hover .probe-mark {{ background-color: {ICON}; }}",
     ".probe-big:hover .probe-mark", True),
    ("the hover of a masked icon",
     f".probe-ico {{ {MASK} background-color: {ICON}; }} "
     f".probe-ico:hover {{ background-color: {CONTRAST}; }}",
     ".probe-ico:hover", False),
    ("an ancestor's :hover over a masked icon",
     f".probe-tab .probe-close {{ {MASK} background-color: {ICON}; }} "
     f".probe-tab:not(.is-active):hover .probe-close {{ background-color: {CONTRAST}; }}",
     ".probe-tab:not(.is-active):hover .probe-close", False),
    ("the hover of a 2px line drawn by ::after",
     f".probe-cap::after {{ height: 0.125rem; background: {ICON}; }} "
     f".probe-cap:hover::after {{ background: {CONTRAST}; }}",
     ".probe-cap:hover::after", False),
    ("an .open state of a masked button",
     f".probe-menu {{ {MASK} background-color: {ICON}; }} "
     f".probe-menu.open {{ background-color: {CONTRAST}; }}",
     ".probe-menu.open", False),
]


def load_check(path):
    spec = importlib.util.spec_from_file_location("css_light_theme_grounds", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def grade(mod, tokens, light):
    """Checks 3 to 5 over a planted light sheet.  The real lists are emptied,
    so only the planted rules can fail."""
    mod.MODE_INDEPENDENT, mod.SITS_ON, mod.UNRENDERED = {}, {}, {}
    failures = []
    light_decls, dark_decls = mod.parse_css(BODY + light), mod.parse_css(DARK)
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
    print(f"css-light-theme-grounds icon-state controls: "
          + ("passed" if not bad else f"FAILED ({bad})"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
