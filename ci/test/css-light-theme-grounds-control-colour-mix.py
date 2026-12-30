#!/usr/bin/env python3
"""css-light-theme-grounds-control-colour-mix.py — planted controls for how
``css-light-theme-grounds.py`` reads ``color-mix()``.

``alpha-tint(tok, pct)`` (styles/defaults.styl) writes
``color-mix(in srgb, <tok> <pct>, transparent)``: the token at that share of
alpha, the same colour as ``rgba(<tok>, <pct>)``.  The check used to take the
hex out of it and drop the share, so a 13% black tint was graded as solid
black, while the identical ``rgba(0,0,0,.13)`` passed.  These controls hold
the reading EXACT in both directions:

* a tint is graded as the ``rgba()`` it equals, and paints the same hex;
* a mix that really is dark or pale stays red: two solid colours mixed (in
  ``srgb``, computed; in another space, each colour as before), a dense tint,
  pale text written as a mix, and text on a tint too dense to read on.

Run by ``css-light-theme-grounds.sh`` before it compiles anything, and alone
with ``python3 -I ci/test/css-light-theme-grounds-control-colour-mix.py``.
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

# (name, planted light rules, selector, flagged?)
CASES = [
    ("solid mix of two dark colours (in srgb) is a dark ground",
     ".probe-solid-mix { background-color: color-mix(in srgb, #000 13%, #1d1c1a); }",
     ".probe-solid-mix", True),
    ("a dense tint of black is a dark ground",
     ".probe-dense-tint { background-color: color-mix(in srgb, #000 90%, transparent); }",
     ".probe-dense-tint", True),
    ("a solid mix in another space is still graded colour by colour",
     ".probe-oklab-mix { background-color: color-mix(in oklab, #000 80%, #1d1c1a); }",
     ".probe-oklab-mix", True),
    ("a mix in oklab that would land light in srgb is still graded colour by colour",
     ".probe-oklab-light { background-color: color-mix(in oklab, #000 10%, #fff); }",
     ".probe-oklab-light", True),
    ("pale text written as a solid mix is pale",
     ".probe-pale-mix-text { color: color-mix(in srgb, #fff 50%, #e4e2df); }",
     ".probe-pale-mix-text", True),
    ("text written as a faint tint is pale",
     ".probe-faint-text { color: color-mix(in srgb, #000 10%, transparent); }",
     ".probe-faint-text", True),
    ("text on a tint of its own colour too dense to read on",
     ".probe-chip-dense { background: color-mix(in srgb, #1e3a8a 90%, transparent); color: #1e3a8a; }",
     ".probe-chip-dense", True),
    ("a 13% black tint (alpha-tint) is not a dark ground",
     ".probe-tint { background-color: color-mix(in srgb, #000 13%, transparent); }",
     ".probe-tint", False),
    ("transparent first, the colour at the remaining share",
     ".probe-tint-first { background-color: color-mix(in srgb, transparent 87%, #000); }",
     ".probe-tint-first", False),
    ("text on a 15% tint of its own colour reads",
     ".probe-chip { background: color-mix(in srgb, #1e3a8a 15%, transparent); color: #1e3a8a; }",
     ".probe-chip", False),
    ("a solid mix that lands light is not a dark ground",
     ".probe-light-mix { background-color: color-mix(in srgb, #000 10%, #fff); }",
     ".probe-light-mix", False),
]

# Each spelling and the colour it is by definition, compared as the hex they
# paint on the window ground.
SAME_AS = [
    ("color-mix(in srgb, #000 13%, transparent)", "rgba(0, 0, 0, 0.13)"),
    ("color-mix(in srgb, transparent 87%, #000)", "rgba(0, 0, 0, 0.13)"),
    ("color-mix(in srgb, #1d1c1a 22%, transparent)", "rgba(29, 28, 26, 0.22)"),
    ("color-mix(in srgb, rgba(0, 0, 0, 0.5) 50%, transparent)", "rgba(0, 0, 0, 0.25)"),
    ("color-mix(in srgb, #000 10%, #fff)", "#e6e6e6"),
    ("color-mix(in srgb, #000 10%, transparent 10%)", "rgba(0, 0, 0, 0.1)"),
    ("color-mix(in srgb, #000 30%, #fff 20%)", "rgba(102, 102, 102, 0.5)"),
    ("color-mix(in srgb, #000 60%, #fff 60%)", "rgba(128, 128, 128, 1)"),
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
    for mix, same in SAME_AS:
        painted = [mod.composite(*c[1:], "#e4e2df") for c in mod.colours_in(mix)]
        want = [mod.composite(*c[1:], "#e4e2df") for c in mod.colours_in(same)]
        ok = painted == want
        bad += not ok
        print(f"  {'ok  ' if ok else 'FAIL'} {mix} paints {painted}, {same} paints {want}")
    print(f"css-light-theme-grounds colour-mix controls: "
          + ("passed" if not bad else f"FAILED ({bad})"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
