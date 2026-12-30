#!/usr/bin/env python3
"""Ship the design system's font files inside a packaged desktop app.

Usage:
    package-design-system-fonts.py STYLES_DIR [PAGE.html ...]

NOT-A-CI-GATE: a packaging step, not a check -- every package build runs it
while it assembles the app (the list is under "ONE implementation" below).

WHY.  `src/frontend/styles/generated/fonts.styl` (written by
`scripts/tokens-to-styl.sh`) points every @font-face at
`../../../../libs/codetracer-design-system/...`.  That is where the fonts are
from a DEVELOPMENT build's stylesheets (`src/build-debug/frontend/styles/`):
four levels up is the repository root, which holds the design-system
submodule.  A PACKAGED app has no repository around it.  From
`<app>/frontend/styles/` four levels up is above the app itself, so no font
file loaded, and the whole interface was drawn in a stand-in face: the
browser's serif on Linux (Nikolay, 2026-12-10).  The macOS app worked on one
machine only because the fonts had been copied into it by hand.  `index.html`
preloads two Space Mono files by the same development path
(`../../libs/codetracer-design-system/...`).

WHAT.  For every stylesheet in STYLES_DIR this copies each font file it names
from the design system into `STYLES_DIR/design-system-fonts/<same subpath>`
and points the stylesheet at the copy.  Only the files named are copied (the
woff2 and ttf), not the whole design system.  Each PAGE (an HTML file of the
packaged app) has its font preloads pointed at the same copies, by a path
relative to where the page sits.

It FAILS (exit 1) when a named file is missing from the design system, when a
stylesheet or page still names something under `libs/` afterwards, or when no
Space Grotesk file ended up packaged at all: a package without its fonts must
be a red build, never a quietly serif window.  Running it twice is harmless.

ONE implementation for every package, so they cannot drift apart:
    Linux (Nix)   nix/packages/default.nix, the `codetracer-electron` step
    macOS app     repro.nim, the `macos-app` target
    Windows app   repro.nim, the `windows-app` target
    AppImage      appimage-scripts/build_appimage.sh
The development build and the tools that read the development tree
(StoryBook, the IsoNim editor, the web build) keep the `libs/` paths, which
are right for them.  Standard library only: it runs on every build host.
"""

from __future__ import annotations

import os
import re
import shutil
import stat
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DESIGN_SYSTEM = REPO_ROOT / "libs" / "codetracer-design-system"
TARGET_NAME = "design-system-fonts"

# What the stylesheets say (from `frontend/styles/`) and what the pages say
# (from the development build's root).  The subpath after the prefix is the
# file's place inside the design system.
CSS_PREFIX = "../../../../libs/codetracer-design-system/"
PAGE_PREFIX = "../../libs/codetracer-design-system/"
# A url ends at a quote, a closing parenthesis or white space.
CSS_URL = re.compile(re.escape(CSS_PREFIX) + r"""([^"')\s]+)""")
PAGE_URL = re.compile(re.escape(PAGE_PREFIX) + r"""([^"')\s]+)""")
# Anything still reaching into the development tree after the rewrite.
LEFTOVER = re.compile(r"""(?:\.\./)+libs/""")
# The check that the main interface face really arrived.
REQUIRED = "SpaceGrotesk_Complete/Fonts/WEB/fonts"


def fail(message: str) -> None:
    print(f"package-design-system-fonts: {message}", file=sys.stderr)
    sys.exit(1)


def make_writable(path: Path) -> None:
    # Copied trees can be read-only (a Nix store, `cp -a` of one).
    mode = path.stat().st_mode
    if not mode & stat.S_IWUSR:
        path.chmod(mode | stat.S_IWUSR)


def copy_font(subpath: str, fonts_dir: Path, named_by: Path) -> None:
    source = DESIGN_SYSTEM / subpath
    if not source.is_file():
        fail(f"{named_by.name} names a font the design system does not have: "
             f"{source}")
    target = fonts_dir / subpath
    if target.is_file():
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)


def rewrite(path: Path, pattern: re.Pattern[str], new_prefix: str,
            fonts_dir: Path) -> int:
    text = path.read_text(encoding="utf-8")
    subpaths = sorted(set(pattern.findall(text)))
    for subpath in subpaths:
        copy_font(subpath, fonts_dir, path)
    if subpaths:
        make_writable(path)
        path.write_text(pattern.sub(lambda m: new_prefix + m.group(1), text),
                        encoding="utf-8")
    return len(subpaths)


def main(argv: list[str]) -> None:
    if len(argv) < 1 or argv[0] in ("-h", "--help"):
        print(__doc__)
        sys.exit(0 if argv else 2)
    styles_dir = Path(argv[0])
    pages = [Path(p) for p in argv[1:]]
    if not styles_dir.is_dir():
        fail(f"no stylesheet folder at {styles_dir}")
    stylesheets = sorted(styles_dir.glob("*.css"))
    if not stylesheets:
        fail(f"no stylesheet in {styles_dir}")
    fonts_dir = styles_dir / TARGET_NAME

    named = 0
    for css in stylesheets:
        named += rewrite(css, CSS_URL, TARGET_NAME + "/", fonts_dir)
    for page in pages:
        if not page.is_file():
            fail(f"no page at {page}")
        # Relative to the page, with `/` on every platform: it is a URL.
        prefix = Path(os.path.relpath(fonts_dir, page.parent)).as_posix() + "/"
        named += rewrite(page, PAGE_URL, prefix, fonts_dir)

    for path in stylesheets + pages:
        if LEFTOVER.search(path.read_text(encoding="utf-8")):
            fail(f"{path} still loads a file from outside the package")
    if not any((fonts_dir / REQUIRED).glob("*.woff2")):
        fail(f"no Space Grotesk file was packaged into {fonts_dir}")

    copied = sum(1 for p in fonts_dir.rglob("*") if p.is_file())
    print(f"package-design-system-fonts: {copied} font files in {fonts_dir} "
          f"({named} names rewritten)")


if __name__ == "__main__":
    main(sys.argv[1:])
