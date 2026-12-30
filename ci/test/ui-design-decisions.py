#!/usr/bin/env python3
"""Every recorded UI design decision is still in the source tree.

THE DEFECT
----------
Part 6's × on the strip tabs had no test, so PR #893 could remove it while every
check stayed as it was. A later three-way merge would also have dropped its
styling without a conflict: one side deleted the block and the other left it
unchanged.

WHAT THIS CHECKS
----------------
`docs/UI-Design-Decisions.md` holds `guard` blocks of `path :: text` pairs. Each
`text` must appear in its `path`. Standard library only and no build, so it runs
in seconds and can be a required status check, unlike the wider suites.

It also enforces the standing rules a source check can judge: no stylesheet
under `src/frontend/styles` sizes anything in px, every `ct-images-*`
icon variable a component uses is defined in both theme files (D-38), and
every panel's empty message is one `empty_states.styl` styles and centres
(D-78).

Raw colours (hex, `rgb()`/`rgba()`, `hsl()`) in component stylesheets are held
by a ratchet: `ci/test/raw-colour-baseline.json` records how many each file had
when the rule started (19 Nov 2026). A file may go down, never up, and a new
file starts at zero. Colours come from the design-system tokens instead.

Run from the repository root:

    python3 ci/test/ui-design-decisions.py

The positive and negative controls run first, so a parser that stopped finding
guards fails here rather than reporting a clean tree.
"""

import re
import sys
from pathlib import Path

DECISIONS_DOC = Path("docs/UI-Design-Decisions.md")
GUARD_BLOCK = re.compile(
    r"^### (D-\d+):[^\n]*\n(?:(?!^### ).)*?^```guard\n(.*?)^```",
    re.MULTILINE | re.DOTALL,
)
SEPARATOR = " :: "


def parse_guards(document):
    """The (decision, path, text) triples of a decisions document."""
    guards = []
    for decision, block in GUARD_BLOCK.findall(document):
        for line in block.splitlines():
            if not line.strip():
                continue
            if SEPARATOR not in line:
                raise ValueError(f"{decision}: malformed guard line: {line!r}")
            path, text = line.split(SEPARATOR, 1)
            guards.append((decision, path.strip(), text.strip()))
    return guards


def missing_guards(guards, read_file):
    """The guards whose text is not in their file, with the reason."""
    missing = []
    for decision, path, text in guards:
        content = read_file(path)
        if content is None:
            missing.append((decision, path, text, "the file is gone"))
        elif text not in content:
            missing.append((decision, path, text, "the text is gone"))
    return missing


STYLES_DIR = Path("src/frontend/styles")
PX_VALUE = re.compile(r"(?<![\w.#$])\d*\.?\d+px\b")
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT = re.compile(r"(?<![:\w])//.*")
QUOTED = re.compile(r"\"[^\"\n]*\"|'[^'\n]*'|url\([^)\n]*\)")


def px_values(stylesheet):
    """The (line number, line) pairs that size something in px.

    The units rule: styles are written in rem or em (root 16px). Comments and
    strings may still mention px.
    """
    blanked = BLOCK_COMMENT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), stylesheet)
    found = []
    for number, line in enumerate(blanked.splitlines(), 1):
        code = LINE_COMMENT.sub("", QUOTED.sub('""', line))
        if PX_VALUE.search(code):
            found.append((number, line.strip()))
    return found


THEME_FILES = (
    Path("src/frontend/styles/default_dark_theme.styl"),
    Path("src/frontend/styles/default_white_theme.styl"),
)
THEME_IMAGE_USE = re.compile(r"\bct-images-[\w-]+")
THEME_IMAGE_DEFINITION = re.compile(r"^(ct-images-[\w-]+)\s*=", re.MULTILINE)


def theme_images_used(stylesheet):
    """The `ct-images-*` names a component stylesheet uses, outside comments."""
    blanked = BLOCK_COMMENT.sub(" ", stylesheet)
    used = set()
    for line in blanked.splitlines():
        used.update(THEME_IMAGE_USE.findall(LINE_COMMENT.sub("", line)))
    return used


def undefined_theme_images(used, theme_sources):
    """(name, theme) pairs for every used name a theme file does not define.

    D-38: Stylus passes an unknown name through as a bare word, so an icon
    variable defined in one theme only compiles to `background-image:
    ct-images-stop` in the other, which the browser drops: a blank icon.
    """
    missing = []
    for theme, source in theme_sources:
        defined = set(THEME_IMAGE_DEFINITION.findall(source))
        missing.extend((name, theme) for name in sorted(used - defined))
    return missing


def read_repo_file(path):
    try:
        return Path(path).read_text(encoding="utf-8")
    except OSError:
        return None


RAW_COLOUR_BASELINE = Path("ci/test/raw-colour-baseline.json")
RAW_COLOUR = re.compile(
    r"(?<![\w&-])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})\b"
    r"|\b(?:rgba?|hsla?)\("
)


def raw_colours(stylesheet):
    """The (line number, line) pairs that write a colour as a raw value.

    Comments and strings (including `url(...)`, where `#` starts a fragment)
    may still mention colours.
    """
    blanked = BLOCK_COMMENT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), stylesheet)
    found = []
    for number, line in enumerate(blanked.splitlines(), 1):
        code = LINE_COMMENT.sub("", QUOTED.sub('""', line))
        if RAW_COLOUR.search(code):
            found.append((number, line.strip()))
    return found


ORIGIN_KIND_ICON = re.compile(r"origin-icons/")


def origin_kind_icons(stylesheet):
    """The (line number, line) pairs that paint one of the old per-kind origin
    icons (`resources/origin-icons/*.svg`).  D-68: the origin button has ONE
    icon, `ICON_ORIGIN`; those hand-drawn icons came back once, unseen, in a
    merge.  Comments may still name them.
    """
    blanked = BLOCK_COMMENT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), stylesheet)
    return [(number, line.strip())
            for number, line in enumerate(blanked.splitlines(), 1)
            if ORIGIN_KIND_ICON.search(LINE_COMMENT.sub("", line))]


VIEW_DIRS = (Path("src/frontend/ui"), Path("src/frontend/viewmodel/views"))
NATIVE_SELECT = re.compile(
    r"^\s*select\(|createElement\((?:cstring)?\"select\"\)|<select[\s>]"
)
NIM_COMMENT = re.compile(r"#.*")


def native_selects(source):
    """The (line number, line) pairs of a Nim view that draws a browser
    `<select>`: the DSL's `select(`, `createElement("select")` or markup.
    D-88: the OS draws its open list, so every drop-down is the design
    system's.  Comments and doc comments may still name one.
    """
    found = []
    for number, line in enumerate(source.splitlines(), 1):
        code = NIM_COMMENT.sub("", line)
        if NATIVE_SELECT.search(code):
            found.append((number, line.strip()))
    return found


def raw_colour_increases(counts, baseline):
    """(path, count, allowed) for every file above its baseline (new files: 0)."""
    return [(path, n, baseline.get(path, 0))
            for path, n in sorted(counts.items()) if n > baseline.get(path, 0)]


EMPTY_STATES_SHEET = Path("src/frontend/styles/components/empty_states.styl")
# Where the desktop's panels are written. GPUI, the TUI, stories and tests
# draw their own way and are not styled by the theme stylesheets.
PANEL_SOURCES = ("src/frontend/*.nim", "src/frontend/ui/**/*.nim",
                 "src/frontend/viewmodel/views/**/*.nim",
                 "src/frontend/viewmodel/collab/**/*.nim")
CLASS_STRING = re.compile(
    r'class\s*=\s*"([^"\n]*)"'           # Karax / IsoNim: class = "..."
    r'|"class",\s*"([^"\n]*)"'             # setAttribute(node, "class", "...")
    r'|\bel\(\s*r\s*,\s*"\w+"\s*,\s*"([^"\n]*)"'  # el(r, "div", "...")
    r"|class=\"([^\"\n]*)\""              # raw HTML in a Nim string
)
EMPTY_MESSAGE_CLASS = re.compile(
    r"^[a-z0-9]+(?:-[a-z0-9]+)*(?:-empty|-empty-overlay|-empty-state|-absence|-no-repo-message)$"
    r"|^empty-overlay$"
)
# Message classes the rule does not cover, each with the reason. A new entry
# needs one as good: "it is a panel, but it looks fine at the top" is not one.
EMPTY_MESSAGE_EXEMPT = {
    "ah-cc-empty": "Agent Harbor's own view; its design is its own (P2c study)",
    "ah-fleet-col-empty": "Agent Harbor: a line in one column of the fleet board",
    "ah-results-empty": "Agent Harbor: a line among the provider groups (P2c study D60)",
    "command-empty-overlay": "the command palette is a drop-down, not a panel",
    "ct-chron-empty": "the Chronology view is mounted in no panel (mountChronologyPresetInto)",
    "kb-empty": "a line in the keyboard-shortcut dialog's list",
    "ct-collab-empty": "a line in the collaboration pop-over's list of peers",
    "test-results-absence": "a note under Test Results' headline, beside its message",
}


def empty_message_classes(source):
    """The empty-message class names a panel's source gives its elements."""
    found = set()
    for match in CLASS_STRING.finditer(source):
        value = next(group for group in match.groups() if group is not None)
        found.update(name for name in value.split() if EMPTY_MESSAGE_CLASS.match(name))
    return found


def unstyled_empty_messages(used, shared_sheet, exempt):
    """The used classes the shared empty-state sheet does not name (D-78)."""
    return sorted(name for name in used - set(exempt)
                  if not re.search(r"\." + re.escape(name) + r"(?![\w-])", shared_sheet))


def run_controls():
    """A scan that matches nothing, or everything, must not look clean."""
    document = (
        "### D-01: first\n\nProse.\n\n```guard\na.styl :: .kept\nb.nim :: gone\n```\n\n"
        "### D-02: no guard\n\nProse only.\n\n"
        "### D-03: third\n\n```guard\nc.nim :: anything\n```\n"
    )
    guards = parse_guards(document)
    assert guards == [
        ("D-01", "a.styl", ".kept"),
        ("D-01", "b.nim", "gone"),
        ("D-03", "c.nim", "anything"),
    ], f"control: parsed {guards}"

    files = {"a.styl": "x .kept y", "b.nim": "nothing here"}
    missing = missing_guards(guards, files.get)
    assert [(m[0], m[1], m[3]) for m in missing] == [
        ("D-01", "b.nim", "the text is gone"),
        ("D-03", "c.nim", "the file is gone"),
    ], f"control: reported {missing}"

    try:
        parse_guards("### D-09: bad\n\n```guard\nno separator\n```\n")
    except ValueError:
        pass
    else:
        raise AssertionError("control: a malformed guard line was accepted")

    stylesheet = (
        ".a\n  padding: 0.5rem 4px\n  // 8px in a comment\n"
        "  /* 2px\n  3px */\n  content: \"9px\"\n  margin: 1em // 6px\n  top: -2px\n"
    )
    found = [number for number, _ in px_values(stylesheet)]
    assert found == [2, 8], f"control: px found on lines {found}"

    used = theme_images_used(
        ".a\n  background-image: ct-images-stop\n  // ct-images-commented\n"
        "  /* ct-images-blocked */\n  mask-image: ct-images-copy\n"
    )
    assert used == {"ct-images-stop", "ct-images-copy"}, f"control: used {used}"
    missing = undefined_theme_images(
        used, [("dark", "ct-images-stop = a\nct-images-copy = b\n"),
               ("light", "ct-images-stop = a\n")]
    )
    assert missing == [("ct-images-copy", "light")], f"control: undefined {missing}"

    colours = raw_colours(
        ".a\n  color: #fff\n  // #123456 in a comment\n  background: rgba(0, 0, 0, 0.5)\n"
        "  mask-image: url(\"a.svg#frag\")\n  border-color: colors-ui-border-primary\n"
        "  /* hsl(1, 2%, 3%) */\n  fill: by-mode(#3b82f6, colors-blue-600)\n  &#id\n"
    )
    assert [n for n, _ in colours] == [2, 4, 8], f"control: colours on lines {[n for n, _ in colours]}"
    assert raw_colour_increases({"a": 3, "b": 1, "c": 2}, {"a": 3, "c": 5}) == [("b", 1, 0)], \
        "control: ratchet"

    kinds = origin_kind_icons(
        ".a .ct-origin-badge-icon\n  mask-image: url(\"../origin-icons/sigma.svg\")\n"
        "  // origin-icons/door.svg in a comment\n  /* origin-icons/globe.svg */\n"
        "  mask-image: ICON_ORIGIN\n"
    )
    assert [n for n, _ in kinds] == [2], f"control: origin icons on lines {[n for n, _ in kinds]}"

    used = empty_message_classes(
        'tdiv(class = "panel-empty hidden"):\n'
        'r.setAttribute(e, "class", "seq-empty")\n'
        'let n = el(r, "div", "cell-empty")\n'
        "'<div class=\"peer-empty\">'\n"
        'tdiv(class = "strip--empty row-empty-note panel-absence empty-overlay"):\n'
    )
    assert used == {"panel-empty", "seq-empty", "cell-empty", "peer-empty",
                    "panel-absence", "empty-overlay"}, f"control: empty classes {used}"
    unstyled = unstyled_empty_messages(
        used, ".panel-empty,\n.seq-empty-slot\n.empty-overlay\n  x: y\n", {"peer-empty": "why"})
    assert unstyled == ["cell-empty", "panel-absence", "seq-empty"], f"control: unstyled {unstyled}"


    selects = native_selects(
        "  ui(r):\n    select(class = \"a\"):\n      option(value = \"1\")\n"
        "  ## a native <select> in a doc comment\n"
        "  let s = r.createElement(\"select\")  # select( in a comment\n"
        "  vm.selectConfig(id)\n  let html = \"<select class='x'>\"\n"
    )
    assert [n for n, _ in selects] == [2, 5, 7], f"control: selects on lines {[n for n, _ in selects]}"


def main():
    run_controls()

    if not DECISIONS_DOC.is_file():
        print(f"FAILED: {DECISIONS_DOC} is missing. Run from the repository root.")
        return 1

    document = DECISIONS_DOC.read_text(encoding="utf-8")
    guards = parse_guards(document)
    if not guards:
        print(f"FAILED: {DECISIONS_DOC} has no guards, so nothing was checked.")
        return 1

    # A decision that lost its whole guard block would otherwise pass unseen.
    headed = set(re.findall(r"^### (D-\d+):", document, re.MULTILINE))
    unguarded = sorted(headed - {guard[0] for guard in guards})
    if unguarded:
        print(f"FAILED: decisions with no guard block: {', '.join(unguarded)}")
        return 1

    missing = missing_guards(guards, read_repo_file)
    if missing:
        print("FAILED: a recorded UI design decision is missing from the code.\n")
        for decision, path, text, reason in missing:
            print(f"  {decision}: {reason}")
            print(f"    file: {path}")
            print(f"    text: {text}")
        print(
            f"\nRestore the decision; see {DECISIONS_DOC}. Do not edit the guard to"
            "\npass this check. If the decision should change, ask Nikolay Fenixov"
            "\n(fenix-ov)."
        )
        return 1

    in_px = [
        (path, number, line)
        for path in sorted(STYLES_DIR.rglob("*.styl"))
        for number, line in px_values(path.read_text(encoding="utf-8"))
    ]
    if in_px:
        print("FAILED: a stylesheet sizes something in px.\n")
        for path, number, line in in_px:
            print(f"  {path}:{number}: {line}")
        print(
            f"\nWrite it in rem (px / 16) or em; see Units in {DECISIONS_DOC}."
        )
        return 1

    used = set()
    for path in sorted((STYLES_DIR / "components").rglob("*.styl")):
        used |= theme_images_used(path.read_text(encoding="utf-8"))
    undefined = undefined_theme_images(
        used, [(str(path), path.read_text(encoding="utf-8")) for path in THEME_FILES]
    )
    if undefined:
        print("FAILED: a component uses an icon variable a theme does not define,"
              "\nso that theme draws no icon (D-38).\n")
        for name, theme in undefined:
            print(f"  {name} is missing from {theme}")
        print("\nPaint a Design System icon with `button-icon()` / `mask-icon()`"
              "\n(button.styl) instead of a per-theme picture.")
        return 1

    kind_icons = [
        (path, number, line)
        for path in sorted(STYLES_DIR.rglob("*.styl"))
        for number, line in origin_kind_icons(path.read_text(encoding="utf-8"))
    ]
    if kind_icons:
        print("FAILED: a stylesheet paints an old per-kind origin icon (D-68).\n")
        for path, number, line in kind_icons:
            print(f"  {path}:{number}: {line}")
        print("\nThe origin button has one icon everywhere, ICON_ORIGIN (button.styl);"
              f"\nsee D-68 in {DECISIONS_DOC}.")
        return 1

    shared_sheet = EMPTY_STATES_SHEET.read_text(encoding="utf-8")
    used = set()
    for pattern in PANEL_SOURCES:
        for path in sorted(Path().glob(pattern)):
            used |= empty_message_classes(path.read_text(encoding="utf-8"))
    unstyled = unstyled_empty_messages(used, shared_sheet, EMPTY_MESSAGE_EXEMPT)
    if unstyled:
        print("FAILED: a panel's empty message is not in the shared empty-state"
              "\nrule, so it can sit at the top of the panel in its own look (D-78).\n")
        for name in unstyled:
            print(f"  .{name}")
        print(f"\nAdd it to {EMPTY_STATES_SHEET}: the shared look, and centring in the"
              "\nspace under the panel's header rows. Check it with the panel open"
              f"\nand empty; see D-78 in {DECISIONS_DOC}.")
        return 1


    selects = [
        (path, number, line)
        for folder in VIEW_DIRS
        for path in sorted(folder.rglob("*.nim"))
        for number, line in native_selects(path.read_text(encoding="utf-8"))
    ]
    if selects:
        print("FAILED: a view draws a browser <select>, whose open list the OS"
              "\ndraws in its own style (D-88).\n")
        for path, number, line in selects:
            print(f"  {path}:{number}: {line}")
        print("\nUse the design system's Dropdown (`renderAgentHarborDropdown`,"
              "\nviews/agent_harbor_dropdown_view.nim) with `select-trigger()`"
              f"\n(button.styl); see D-88 in {DECISIONS_DOC}.")
        return 1

    baseline = {}
    if RAW_COLOUR_BASELINE.is_file():
        import json
        baseline = json.loads(RAW_COLOUR_BASELINE.read_text(encoding="utf-8"))["files"]
    colour_lines = {
        str(path): raw_colours(path.read_text(encoding="utf-8"))
        for path in sorted((STYLES_DIR / "components").rglob("*.styl"))
    }
    counts = {path: len(lines) for path, lines in colour_lines.items() if lines}
    increases = raw_colour_increases(counts, baseline)
    if increases:
        print("FAILED: a component stylesheet gained a raw colour value.\n")
        for path, n, allowed in increases:
            print(f"  {path}: {n} (allowed {allowed})")
            for number, line in colour_lines[path]:
                print(f"    {number}: {line}")
        print("\nUse a design-system token (colors-ui-*, colors-editor-*); see"
              "\nlibs/codetracer-design-system/docs/foundations/color.md. Don't raise"
              f"\nthe count in {RAW_COLOUR_BASELINE}.")
        return 1
    lowered = [(p, counts.get(p, 0), b) for p, b in sorted(baseline.items()) if counts.get(p, 0) < b]

    print(f"OK: {len(guards)} guards across {len(headed)} UI design decisions;"
          " no px in the stylesheets; every theme icon is defined in both themes;"
          " no per-kind origin icons;"
          f" {len(used)} empty-message classes, each in the shared rule or exempt;"
          f" {sum(counts.values())} raw colours in components, none new.")
    if lowered:
        print(f"Fewer raw colours than {RAW_COLOUR_BASELINE} allows; lower it:")
        for path, n, b in lowered:
            print(f"  {path}: {n} (baseline {b})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
