#!/usr/bin/env python3
"""css-light-theme-grounds.py — the light theme paints its grounds light, and
the text and outlines on them dark enough to read.

WHY THIS EXISTS
---------------
With ``theme: "default_white"`` the desktop applied Monaco's light
``codetracerWhite`` theme, but every panel, the editor's ground included,
stayed on the dark surfaces: ``#282828`` behind the editor and ``#1b1b1b``
splitters, exactly as in the dark theme.  The panel rules read the generated
design-token variables (``src/frontend/styles/generated/*.styl``), and those
carried only the design system's DEFAULT value, which is its Dark mode, into
BOTH stylesheets.  codetracerWhite's text (``#464646``) then sat on
``#282828``: 1.56:1.

Nothing failed.  Stylus compiled both themes clean, the token-resolution
guard saw only resolved values, and the light build differed from the dark one
only in the handful of rules that read the theme file's own SCREAMING_CASE
palette.  The defect is a property of the compiled LIGHT stylesheet, so that
is what this reads.

WHAT IT CHECKS
--------------
Each GROUND below is a rule the window paints a surface with, and the
design-token variable that rule paints it from.  For each one:

  1. the DARK stylesheet paints it with the token's Dark value — the
     instrument check: it proves the selector and the token named here are
     the ones the stylesheet really uses, so a renamed rule fails here rather
     than passing vacuously;
  2. the LIGHT stylesheet paints it with the token's LIGHT value — the
     design system's ``Light`` mode of the ``mapped`` layer, the palette the
     terminal's light chrome already paints from.

Token values come from ``src/frontend/styles/generated/design_tokens.nim``,
which carries every ``mapped`` colour token resolved in both modes and which
``ci/test/design-tokens-fresh.sh`` holds to the pinned design system.

Then the editor: Monaco's own surface is transparent over its pane (the
``.monaco-editor-background`` rule in ``components/text_editor.styl``), and
so is its gutter in both modes (``TRANSPARENT_GROUNDS``), so the editor's
ground IS the panel ground, and the light theme's default text
(``codetracerWhite.json``'s default token rule) must be readable on it —
WCAG 2.x AA for body text, 4.5:1.

Then EVERY ground (added for GitHub issue #858).  The grounds above are the
ones the window is mostly made of, and fixing them left dozens of rules that
still painted dark under the light theme: they carried hard-coded hex
(``#3c3c3c`` session tabs, ``#252526`` diff menu, ``var(--bg-hover,
#2a2b34)`` agent panels, ...) instead of a token, so no token change could
reach them and no check above could see them.  Every surface follows the
selected mode — a theme does not keep the other mode's surfaces — so the
light sheet is now read whole:

  3. every ``background`` / ``background-color`` / ``background-image``
     declaration of the LIGHT stylesheet, and every custom property
     (``--x``) that such a declaration reads through ``var(--x)``, is split into the colours it names — hex of
     3, 4, 6 or 8 digits, ``rgb()`` / ``rgba()`` (comma or space syntax), a
     ``color-mix()`` as the one colour it paints (with ``transparent``, the
     other colour at its share as alpha, which is what ``alpha-tint()``
     writes: ``ci/test/css-light-theme-grounds-control-colour-mix.py`` holds
     that to the ``rgba()`` it equals and keeps solid mixes red), the
     dark CSS named colours, each stop of a gradient, and each ``var()``
     fallback (the fallback is what paints wherever the property is unset)
     unless the property is defined on ``:root``, which reaches every
     element, so the fallback cannot paint — and a colour whose WCAG
     relative luminance is below ``DARK_LUMINANCE`` fails;
  4. unless the colour already follows the mode — it is a design token's
     Light value, and the dark sheet does not paint that same colour at the
     same place (``follows_mode``: icons painted through a mask and
     text-colour hairlines are ink whose Light value the design system made
     dark, not grounds; a colour hard-coded for every theme paints the same
     in both sheets and is caught), and the rule is shaped like ink: it
     paints through a mask or a glyph image, or one of its sides is a line's
     or a dot's (``ink_shaped``; a custom property counts when every rule
     that reads it into a background is so shaped, ``read_as_ink``; a state
     rule — a ``:hover``, ``.open`` or ancestor-``:hover`` that only
     recolours such an element — counts when its element is one an ink rule
     draws, ``ink_state_of``), so a
     text or icon token spread over a pane is still a dark ground —
     or the rule's selector is in ``MODE_INDEPENDENT``, matched EXACTLY
     against one member of the rule's selector list, never by substring, so
     a new rule cannot hide under an old entry.  The list is self-checking:
     an entry whose selector no longer appears in the light sheet, or no
     longer paints dark there, fails too, so it cannot outlive its rule.
     A colour that is dark or pale by ROLE (an icon's fill, an inverse-video
     cursor, a disabled control's text) is exempt from this check and from
     check 5 when its selector is in ``INK_BY_ROLE``, which self-checks the
     same way.  The progress pie's idle wedge is recognised by its structure
     instead (``load_pie_idle_wedges``): the ``--ah-pie-wedge`` of an
     ``.ah-pie-on-<ground>.ah-pie-idle`` rule in the generated pie-ink sheet,
     at the Light value that sheet gives it, so a new ground or hover state
     the generator adds needs no entry here.

Then EVERY foreground (added for the light theme's pale text and white
checkbox outlines, codetracer-pm issue 2026-10-21).  Making every ground
light left the ink written for the dark ground where it was: caption text
``#b0b0b0`` (2:1 on the light tab bar), pale cyan ``#a5f3fc`` (1.2:1), and
checkbox strokes in translucent white (1.0:1).  Text and outlines drawn on a
light ground are part of that surface, so:

  5. every ``color``, ``caret-color``, ``text-decoration(-color)``,
     ``outline(-color)``, ``column-rule(-color)`` and ``border*`` colour
     (shorthand, side, logical side, ``-color`` longhand; placeholder text is
     ``color`` on a ``::placeholder`` selector) of the LIGHT stylesheet, and
     every custom property such a declaration reads, is graded against the
     GROUND it sits on, and one below ``MIN_FOREGROUND_CONTRAST`` (3:1, WCAG
     2.x's large-text and non-text floor; its comment says why not 4.5:1)
     fails.  The ground is found from the selector alone
     (``foreground_ground``): the element's own background (its selector,
     then that selector without the last pseudo-class or pseudo-element),
     else each ancestor the selector names, innermost first, else the
     window ground; translucent layers composite outward, ``var()`` resolves
     through the element's and its ancestors' custom properties and then
     ``:root``.  A border, an outline or a column rule is an EDGE and reads
     against what surrounds the element, so its own fill is skipped.  Where
     the markup puts an element on a surface its selector does not name, the
     commented, self-checking ``SITS_ON`` map says which, and the colour is
     graded against that surface instead (it is not exempted);
  6. unless the colour follows the mode: it is opaque and is a design
     token's Light value that the dark sheet does not paint at the same place
     (``follows_mode``, as in check 4) and that token may paint the
     property's role (``fit_for_role``: text is never painted in a surface,
     border or divider token, the role check 4 asks of a rule's shape), or
     it is a token of the property's role — ``colors-ui-border-*`` for an
     edge, ``colors-ui-text-*`` / ``colors-ui-icon-*`` for text — that has
     the same value in both modes (``role_tokens``: ``border/information``
     is #93c5fd in each, and whether that suits a light ground is the design
     system's question); in both cases the tokens for ink on a coloured
     surface (``*-on-color*``, ``*-on-action*``, ``border/contrast``) count
     only on a ground the design system made for them (the Light value of an
     action, alert or on-colour surface token), never on the window ground
     or any other surface —
     or it is drawn on a MODE_INDEPENDENT surface, dark in both modes, whose
     foregrounds the light theme does not change and this check does not
     grade, or its rule is in the self-checking ``UNRENDERED`` list (markup
     nothing renders, cross-checked against the footer guard's own list).

Translucent colours are graded by what they PAINT: composited over the light
sheet's own window ground (``body``'s background) with ordinary source-over
alpha in sRGB, as the browser blends them.  An alpha-0 colour is the ground
itself, a faint tint is nearly so, and a scrim is graded by the grey it
leaves: ``rgba(0,0,0,.5)`` lands mid-grey and passes, ``rgba(0,0,0,.9)``
lands near-black and fails.  This is the window ground, not each element's
real backdrop (which is not knowable statically), and it is the ground a
dark-on-light defect shows up against.
A translucent FOREGROUND is composited the same way over the ground check 5
finds for it, and the contrast is taken between the two results.

Values this cannot grade are skipped, and the reasons are deliberate:
``url()`` images; ``transparent``, ``none``, ``inherit``, ``currentColor``;
and unresolved identifiers, which ``ci/test/css-token-resolution.sh`` owns.
An element's own ``opacity`` is not folded into its colour: it dims the
element's text with it, so it is not a property of the ground alone.  A
foreground's ground is what its selector says about the DOM and no more
(plus ``SITS_ON``): an ancestor the selector does not name is not knowable
statically, and the window ground stands for it, as it does for check 3.

The web IDE ships no light sheet of its own: its deployment carries the
dark ``_electron`` sheet (``web_deployment.nim`` ``rendererThemeStylesPath``)
and ``renderer.nim``'s ``loadTheme`` resolves any other theme to the same
``{name}_theme_electron.css`` the desktop loads, so the light sheet graded
here IS the web IDE's.  The retired tup build's other light output,
``default_white_theme.css``, was the palette file compiled alone; it defined
variables only and compiled to an empty sheet, and nothing read it.

Usage: css-light-theme-grounds.py --repo-root DIR --light CSS --dark CSS
"""

import argparse
import json
import re
import sys
from pathlib import Path

# (selector, property, design-token variable, what it is).  The selector is
# matched EXACTLY against one member of a rule's selector list.
GROUNDS = [
    ("body", "background-color", "colors-ui-surface-base-canvas",
     "the window's ground"),
    (".lm_content", "background-color", "colors-ui-surface-base-panel",
     "every panel's ground, and the editor's (Monaco is transparent over it)"),
    (".lm_splitter", "background", "colors-ui-surface-base-canvas",
     "the splitters between panels"),
    (".lm_tab", "background-color", "colors-ui-surface-base-panel",
     "a pane tab"),
    (".event-selected", "background", "colors-editor-surface-select",
     "a selected row (the call trace's, the event log's)"),
]

# (selector, property, what it is): rules that must paint NOTHING in either
# mode, so the ground under them shows through.  The editor's gutter was a
# GROUNDS entry in the panel token; it is transparent on purpose since the
# editor's active-line and gutter parity work (text_editor.styl), so the
# exec-row highlight runs unbroken across the gutter over the panel ground
# (`.lm_content`, above).  A gutter that paints a colour again, in either
# sheet, fails here.
TRANSPARENT_GROUNDS = [
    (".margin-view-overlays div", "background-color",
     "the editor's gutter, over the panel ground"),
]

EDITOR_GROUND_SELECTOR = ".lm_content"
MONACO_SURFACE_SELECTOR = ".monaco-editor-background"
MIN_TEXT_CONTRAST = 4.5

# Watch rows share the Variables pane's ground. Pin their semantic colours,
# including the active toggle's ink: a contrast-only check could miss pale
# active text while its accidentally dark fill still makes it readable.
# The last column preserves the dark stylesheet's existing appearance; the
# light column is resolved from the design system, never copied from output.
# (D-127: "Hide watches from other processes" is no longer a button with its
# own outline and "on" fill: it is the shared checkbox with its words
# (D-137, was a switch), `.ct-check-button` + `.ct-checkmark` in
# checkmark.styl, whose colours the design system's Checkbox page pins.)
WATCH_COLOURS = [
    (".isonim-state .value-watch.watch-invalid .value-expanded-text", "color",
     "colors-ui-text-primary-body-subtle", "#b4b4b4"),
    (".isonim-state .value-watch.watch-pending .value-expanded-text", "color",
     "colors-ui-text-primary-body-subtle", "#b4b4b4"),
]

# Below this WCAG relative luminance a colour is a DARK ground.  0.05 is the
# threshold #858 was measured with.  Every Light-mode `surface/primary/*` and
# `surface/base/*` token sits far above it (the darkest, `surface/primary/
# disabled` #7a756a, is 0.18), so no ground taken from the Light tokens comes
# near the line.
DARK_LUMINANCE = 0.05

# Surfaces that are dark in BOTH modes on purpose.  The video loupe's
# canvas shows magnified pixels, judged against the ground they were
# recorded on; the remove chip floats over a pasted image's thumbnail, so it
# keeps a dark chip with light text that reads over any pixels; the Tooltip
# is an inverse chip.  (The media stages themselves, the Video Player's and
# the Frame Viewer's, and the loupe's readout, are no longer here: since the
# D-72 and D-73 restyles they paint `surface/base/canvas` and the raised box
# in each mode, so they follow the mode like any other surface.)  Keys are
# the COMPILED selectors, matched exactly; see check 4 in the header.
MODE_INDEPENDENT = {
    ".video-player-component .video-player-loupe-canvas":
        "the video loupe's magnified pixels (components/video_player.styl)",
    ".agent-ha-container .agent-paste-thumb .agent-paste-remove:hover":
        "the remove chip over a pasted image's thumbnail (components/agent_activity.styl)",
    ".custom-tooltip":
        "the Tooltip, an inverse dark chip in both modes (D-44, tooltip-look() in components/button.styl)",
    ".ct-tooltip":
        "the Tooltip, an inverse dark chip in both modes (D-44, tooltip-look() in components/button.styl)",
}

# The properties that draw a FOREGROUND: text, its caret and decoration, and
# the edges an element is outlined with (a border shorthand or any side or
# logical side of it, its colour longhands, an outline, a column rule).
# `border-radius`, `-width`, `-style` and `-collapse` name no colour and do not
# match.  Placeholder text is `color` on a `::placeholder` selector.
FOREGROUND_PROP_RE = re.compile(
    r"color|caret-color|text-decoration(-color)?|outline(-color)?|column-rule(-color)?"
    r"|border(-(top|right|bottom|left|block|inline)(-(start|end))?)?(-color)?")

# The least contrast a foreground may have with its ground.  3:1 is WCAG 2.x's
# floor for large text (SC 1.4.3) and for the graphical objects and component
# boundaries a border or an outline draws (SC 1.4.11):
# https://www.w3.org/TR/WCAG21/#contrast-minimum and
# https://www.w3.org/TR/WCAG21/#non-text-contrast.  Not the 4.5:1 for body
# text, which the editor's own text is held to above: the compiled sheet does
# not say how large any text is, and the design system's own Light text
# tokens sit under 4.5:1 on its own window ground (`text/primary/caption`
# #7a756a is 4.25:1 on #f8f6f2, `text/success/primary` 3.05:1), so 4.5:1
# here would grade the design system rather than whether a rule follows the
# mode.  The defect this guards against — ink written for the dark ground —
# sits far below 3:1 on a light one (#b0b0b0 2.0:1, #a5f3fc 1.2:1, a white
# hairline 1.0:1).
MIN_FOREGROUND_CONTRAST = 3.0

# Where the DOM puts a foreground on a surface its selector does not name.
# A compiled selector says which ancestors it requires, and nothing else, so
# a notice that is a child of a stage cannot be seen to sit on it.  Each
# entry names the surface the element is a child of in the markup, and the
# foreground is then graded against THAT surface's paint: it is not
# exempted, it must still read there.  Keys and values are compiled
# selectors, matched exactly.  Self-checking: an entry whose key no longer
# appears in the light sheet, or that no longer turns any colour from
# failing on the window ground to passing on its surface, fails.
#
# Empty since the Video Player's stage paints `surface/base/canvas` (D-73):
# its notices, its startup box and its loupe, which were listed here as
# children of a stage dark in both modes, now read on the panel ground as
# well, so no entry changes a verdict (the loupe's white ring is a role,
# INK_BY_ROLE), and the RGBA readout line and the startup label are gone.
SITS_ON = {}

# Foreground rules whose markup nothing in the frontend renders, so a pale
# colour in them never meets a pixel.  Each is the compiled selector of an
# entry in the footer guard's `UNREACHABLE_SELECTORS`
# (src/tests/gui/page-objects/status-footer-contrast.ts), which asserts
# against the frontend sources that the class is still unrendered and holds
# the evidence; status_bar.styl says why the colour is left alone rather than
# adjusted.  Self-checking: an entry must still be listed there, still appear
# in the light sheet, and still carry a colour this check would fail.
UNRENDERED = {
    "#status #status-base .whitespace-set": "whitespace-set",
}

# The role of the six veiled hide-icon rules at the end of INK_BY_ROLE.
VEILED_TAB_HIDE_ICON = ("the agent-settings tab's hide icon under the settings sheet's veil, a mask "
                        "(sheet-veiled(TAB_ICON_COLOR_HOVER), components/agent_activity.styl)")

# Rules whose dark or pale colour in the light sheet is right BY ROLE, which
# neither the ink shape (``ink_shaped``) nor a token's Light value can show:
#   * an inverse-video block cursor, whose ground IS the text colour of the
#     shell it sits in.
# (The progress pie's idle wedge, an icon's fill drawn as a background on an
# element of icon size, is the same kind of rule, but it is recognised by its
# structure, not listed here: see PIE_INKS_SHEET.)
# Matched EXACTLY against one selector of the rule, and exempt from check 4
# (a dark ground) and check 5 (a pale foreground) only.  Self-checking like
# MODE_INDEPENDENT and UNRENDERED: an entry whose selector no longer appears
# in the light sheet, or that neither check would fail any more, fails, so it
# cannot outlive its rule.  Add an entry only with the role it plays; a colour
# that is merely wrong for the light ground gets the token of its role.
SLIDER_HANDLE = ("the shared slider handle, the design system's Slider "
                 "(slider-handle(), components/shared_widgets.styl, or its copy "
                 "for the native range thumb in components/frame_viewer.styl)")
KNOCK_OUT_HALO = ("the selected commit's graph-dot halo, the row's own fill so it cuts the graph "
                  "line (components/vcs.styl)")
INK_BY_ROLE = {
    # The shared slider handle, `slider-handle()` (shared_widgets.styl, D-73):
    # "a 10x16 handle with 3px corners in `icon/primary/default`, one step
    # stronger under the pointer", the design system's Slider.  A dark
    # handle on a light rail is the role; it is not ink-shaped only because
    # 10x16 is wider than a line (INK_MAX_SIDE).  The Frame Viewer's native
    # range thumb does not call `slider-handle()`: frame_viewer.styl copies
    # its geometry and colours by hand.  Exactly these selectors: the rail,
    # the fill and anything else near them are still graded.
    ".isonim-terminal-output .ct-term-track-thumb": SLIDER_HANDLE,
    ".isonim-terminal-output .ct-term-track-wrap:hover .ct-term-track-thumb": SLIDER_HANDLE,
    ".video-player-component .ct-vp-track-thumb": SLIDER_HANDLE,
    ".video-player-component .ct-vp-track-wrap:hover .ct-vp-track-thumb": SLIDER_HANDLE,
    ".frame-viewer-component .frame-viewer-frame-range::-webkit-slider-thumb": SLIDER_HANDLE,
    ".frame-viewer-component .frame-viewer-frame-range:hover::-webkit-slider-thumb": SLIDER_HANDLE,
    # The selected commit's graph dot (vcs.styl): its outline is the row's
    # own fill on purpose, a knock-out ring that cuts the graph line around
    # the dot, so it is 1:1 on that row by role, in both modes.
    ".vcs-commit-header-selected .vcs-gc-dot:not(.vcs-gc-dot-hollow)": KNOCK_OUT_HALO,
    ".vcs-commit-header-selected .vcs-gc-dot-hollow": KNOCK_OUT_HALO,
    ".shell-component .shell-cursor":
        "the shell's inverse-video block cursor, painted in its text colour (components/shell.styl)",
    # The legend's "matched" swatch is the 2px line `.ct-seq-legend-swatch`
    # draws (sequence_diagram.styl); this class on the same element only
    # recolours it, so ``ink_state_of`` cannot see the line from its rule.
    ".ct-seq-swatch-matched":
        "the Sequence Diagram legend's matched swatch, a 2px line in an icon token "
        "(components/sequence_diagram.styl)",
    # The hide (x) icon of the agent-settings tab, under the open settings
    # sheet's veil: `sheet-veiled(TAB_ICON_COLOR_HOVER)` (agent_activity.styl)
    # mixes the icon token toward the veil, so it is an icon's fill in no
    # token's Light value.  Its shape is the strip button's mask.
    "body:has(#auto-hide-overlay.auto-hide-overlay-left.visible .agent-settings-host:not(:empty)) #auto-hide-strip-left .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
    "body:has(#auto-hide-docked-left.docked-open .agent-settings-host:not(:empty)) #auto-hide-strip-left .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
    "body:has(#auto-hide-overlay.auto-hide-overlay-right.visible .agent-settings-host:not(:empty)) #auto-hide-strip-right .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
    "body:has(#auto-hide-docked-right.docked-open .agent-settings-host:not(:empty)) #auto-hide-strip-right .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
    "body:has(#auto-hide-overlay.auto-hide-overlay-bottom.visible .agent-settings-host:not(:empty)) #auto-hide-bottom-strip .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
    "body:has(#auto-hide-docked-bottom.docked-open .agent-settings-host:not(:empty)) #auto-hide-bottom-strip .auto-hide-strip-tab.active .auto-hide-strip-tab-hide:hover":
        VEILED_TAB_HIDE_ICON,
}
# The magnifier loupe's ring (video_player.styl, D-40) stays white in both
# themes because it sits on the video's pixels, not on the stage around
# them, which now paints `surface/base/canvas`; the loupe follows the
# pointer over the frame.  Its canvas is MODE_INDEPENDENT; the ring is its
# edge, which is graded on what surrounds it, so it is listed by role.
INK_BY_ROLE[".video-player-component .video-player-loupe-canvas"] = (
    "the video loupe's white ring, drawn over the video's pixels (D-40, "
    "components/video_player.styl)")
INK_BY_ROLE_HITS = set()

# The progress pie's idle wedge: an icon's fill (the idle role's ink is the
# icon token `colors-ui-icon-primary-default`, dark in Light), drawn as a
# conic-gradient background on an element of icon size, so ``ink_shaped``
# cannot see it as ink.  Its inks are not this check's to grade: they are
# generated per ground and per role by `pieStylesheet` in
# `styles/agent_harbor_palette.nim` into PIE_INKS_SHEET, and the
# viewmodel unit test `test_agent_harbor_pie.nim` holds the committed sheet
# equal to the generator's output and every role's ink at 3.3:1 or more
# against every ground the generator knows, in both modes.  So the role is
# recognised by the sheet's STRUCTURE, not a list of selectors: every rule of
# that sheet whose last compound selector is `.ah-pie-on-<ground>.ah-pie-idle`
# (the grounds and the hovered fills over them alike) and that sets
# PIE_WEDGE_PROP, at the Light value the sheet gives it (`by-mode(<Dark>,
# <Light>)`).  Only that property, at that colour, on that selector is
# exempt, from check 4 only.  Self-checking: the sheet must still be the
# generated one and hold at least one such rule, every one of them must
# appear in the light sheet (or this parser has drifted from Stylus's
# output), and at least one must still paint dark there.
PIE_INKS_SHEET = "src/frontend/styles/components/agent_harbor_pie_inks.styl"
PIE_INKS_GENERATED = ("// GENERATED from `styles/agent_harbor_palette.nim` "
                      "`pieStylesheet`")
PIE_WEDGE_PROP = "--ah-pie-wedge"
PIE_IDLE_CLASS = ".ah-pie-idle"
PIE_GROUND_CLASS_RE = re.compile(r"\.ah-pie-on-[-a-z0-9]+")
PIE_IDLE_WEDGE_ROLE = ("the idle progress pie's wedge, an icon fill "
                       "(components/agent_harbor_pie_inks.styl)")
PIE_IDLE_WEDGE_HITS = set()
BY_MODE_RE = re.compile(r"by-mode\(\s*([^,()]+?)\s*,\s*([^,()]+?)\s*\)")
CLASS_RE = re.compile(r"\.[-a-zA-Z0-9_]+")

# `background-image` too: a gradient written there paints exactly as one in
# the shorthand does (the welcome screen's upload ring was one).
BACKGROUND_PROPS = ("background", "background-color", "background-image")

# The most a side of an ink rule may measure: a hairline, a trace line or a
# dot, not a pane.  The call tree's dots are 0.3125em, its lines 0.0625em; the
# trace chevron's baseline and the call trace's loading sweep are 2px tall.
INK_MAX_SIDE = {"px": 8.0, "em": 0.5, "rem": 0.5}
INK_SIDE_RE = re.compile(r"(\d*\.?\d+)(px|em|rem)")

# The CSS named colours (https://www.w3.org/TR/css-color-4/#named-colors)
# whose relative luminance is below DARK_LUMINANCE.  The others cannot paint
# a dark ground, so they need not be recognised.
DARK_NAMED = {
    "black": "#000000", "navy": "#000080", "darkblue": "#00008b",
    "mediumblue": "#0000cd", "midnightblue": "#191970", "maroon": "#800000",
    "indigo": "#4b0082",
}

HEX_RE = re.compile(r"#([0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})\b")
RGB_RE = re.compile(r"rgba?\(([^()]*)\)", re.I)
VAR_READ_RE = re.compile(r"var\(\s*(--[-a-zA-Z0-9_]+)")

RULE_RE = re.compile(r"([^{}]+)\{([^{}]*)\}")
DECL_RE = re.compile(r"([-a-zA-Z0-9_]+)\s*:\s*([^;]+);")


def parse_css(text):
    """Every (selector, property, value, important) in source order."""
    out = []
    for sel_text, body in RULE_RE.findall(text):
        selectors = [re.sub(r"\s+", " ", s).strip() for s in sel_text.split(",")]
        for prop, value in DECL_RE.findall(body):
            value = value.strip()
            important = value.endswith("!important")
            value = value[: -len("!important")].strip() if important else value
            for s in selectors:
                out.append((s, prop.strip().lower(), value, important))
    return out


def winning(decls, selector, prop):
    """The value the cascade gives `prop` among rules with exactly `selector`:
    the last !important declaration, else the last one.  Same selector, same
    specificity, so source order decides."""
    hits = [(v, imp) for s, p, v, imp in decls if s == selector and p == prop]
    if not hits:
        return None
    important = [v for v, imp in hits if imp]
    return important[-1] if important else hits[-1][0]


def norm_hex(value):
    m = re.fullmatch(r"#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})", (value or "").strip())
    if not m:
        return None
    h = m.group(1).lower()
    if len(h) == 3:
        h = "".join(c * 2 for c in h)
    return "#" + h


def token_var(path):
    # scripts/tokens-to-styl.sh's `path_to_var`: each path part lower-cased,
    # runs of anything but [a-z0-9] collapsed to one hyphen, parts joined by
    # hyphens.
    parts = []
    for part in path.split("/"):
        p = re.sub(r"[^a-z0-9]+", "-", part.strip().lower().replace("&", " and "))
        parts.append(re.sub(r"-{2,}", "-", p).strip("-") or "token")
    return "-".join(parts)


def load_tokens(nim_file):
    """{stylus variable: (dark hex, light hex)} from design_tokens.nim."""
    text = nim_file.read_text(encoding="utf-8")
    paths = dict(re.findall(r'^\s+(dt\w+) = "([^"]+)"$', text, re.M))
    hexes = re.findall(r'^\s+(dt\w+): \["(#[0-9a-f]{6})", "(#[0-9a-f]{6})"\]', text, re.M)
    modes = re.search(r"DesignMode\* = enum(.*?)\n\n", text, re.S)
    if not modes or re.findall(r"dm(\w+)", modes.group(1))[:2] != ["Dark", "Light"]:
        raise SystemExit(f"FAIL: {nim_file}: expected DesignMode members dmDark, dmLight in that order")
    out = {}
    for ident, dark, light in hexes:
        if ident in paths:
            out[token_var(paths[ident])] = (dark, light)
    if not out:
        raise SystemExit(f"FAIL: {nim_file}: no resolved tokens read (has its format changed?)")
    return out


def luminance(hex_colour):
    def chan(c):
        c = c / 255.0
        return c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (int(hex_colour[i:i + 2], 16) for i in (1, 3, 5))
    return 0.2126 * chan(r) + 0.7152 * chan(g) + 0.0722 * chan(b)


def contrast(a, b):
    la, lb = sorted((luminance(a), luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def parse_rgb_channels(args):
    """(r, g, b, alpha) from the inside of rgb()/rgba(), comma or space
    syntax (`rgba(0,0,0,.5)`, `rgb(0 0 0 / 50%)`), or None."""
    parts = [p for p in re.split(r"[\s,/]+", args.strip()) if p]
    if len(parts) not in (3, 4):
        return None
    try:
        rgb = [round(float(p[:-1]) * 2.55) if p.endswith("%") else round(float(p))
               for p in parts[:3]]
        alpha = 1.0
        if len(parts) == 4:
            a = parts[3]
            alpha = float(a[:-1]) / 100 if a.endswith("%") else float(a)
    except ValueError:
        return None
    return tuple(max(0, min(255, c)) for c in rgb) + (max(0.0, min(1.0, alpha)),)


def split_top_level(text, sep=","):
    """`text` cut at each `sep` outside parentheses."""
    out, buf, depth = [], "", 0
    for c in text:
        depth += {"(": 1, ")": -1}.get(c, 0)
        if c == sep and depth == 0:
            out.append(buf)
            buf = ""
        else:
            buf += c
    return out + [buf]


MIX_PERCENT_RE = re.compile(r"^(?:(\d*\.?\d+)%\s+)?(.*?)(?:\s+(\d*\.?\d+)%)?$", re.S)


def mix_colour(inner):
    """The (r, g, b, alpha) a `color-mix(<inner>)` paints, or None when this
    cannot say.  CSS Color 5 (https://www.w3.org/TR/css-color-5/#color-mix):
    each colour takes an optional percentage; a missing one is 100% less the
    other (both missing: 50% each); a sum above 100% is scaled down to 100%,
    and a sum below it scales the result's alpha by the sum.  Mixing is done
    on premultiplied alpha.

    Mixed with `transparent`, the result is the other colour at its share as
    alpha, in ANY interpolation space: `transparent` is premultiplied zero
    and its hue is powerless, so it adds nothing but transparency.  That is
    the shape `alpha-tint()` (styles/defaults.styl) writes, and it is by
    definition the same colour as `rgba(<colour>, <share>)`.  Two real
    colours are mixed only `in srgb` (channel by channel, gamma-encoded);
    another space returns None and the caller grades the colours named in it
    one by one, as it always did."""
    parts = split_top_level(inner)
    if len(parts) != 3:
        return None
    space = parts[0].split()
    if len(space) < 2 or space[0].lower() != "in":
        return None
    comps = []
    for part in parts[1:]:
        m = MIX_PERCENT_RE.match(part.strip())
        if not m or (m.group(1) and m.group(3)):
            return None
        pct = m.group(1) or m.group(3)
        pct = float(pct) if pct is not None else None
        if pct is not None and not 0 <= pct <= 100:
            return None
        spelling = m.group(2).strip()
        if spelling.lower() == "transparent":
            comps.append(((0, 0, 0, 0.0), pct, True))
            continue
        found = colours_in(spelling)
        if len(found) != 1:
            return None  # a var() without a fallback, an unknown name, ...
        comps.append((found[0][1:], pct, False))
    (c1, p1, t1), (c2, p2, t2) = comps
    if p1 is None and p2 is None:
        p1 = p2 = 50.0
    elif p1 is None:
        p1 = 100.0 - p2
    elif p2 is None:
        p2 = 100.0 - p1
    total = p1 + p2
    if total <= 0:
        return None
    w1, w2, scale = p1 / total, p2 / total, min(total, 100.0) / 100.0
    if not (t1 or t2) and space[1].lower() != "srgb":
        return None
    alpha = c1[3] * w1 + c2[3] * w2
    if alpha <= 0:
        return (0, 0, 0, 0.0)
    rgb = tuple(round((c1[i] * c1[3] * w1 + c2[i] * c2[3] * w2) / alpha) for i in range(3))
    return rgb + (alpha * scale,)


def colour_mixes(value):
    """Each top-level `color-mix(...)` of `value`, as (start, end, inner)."""
    out, i = [], 0
    for m in re.finditer(r"color-mix\(", value, re.I):
        if m.start() < i:
            continue
        depth, j = 1, m.end()
        while j < len(value) and depth:
            depth += {"(": 1, ")": -1}.get(value[j], 0)
            j += 1
        if depth:
            break
        out.append((m.start(), j, value[m.end():j - 1]))
        i = j
    return out


def colours_in(value):
    """Every colour `value` names, as (spelling, r, g, b, alpha): each
    `color-mix()` this can resolve (``mix_colour``), as the one colour it
    paints, then each hex, each rgb()/rgba(), each dark named colour —
    wherever it sits, so gradient stops and var() fallbacks are included.  A
    `color-mix()` that cannot be resolved is left in place, so the colours
    named inside it are each graded as if solid, as before.  `url()`
    arguments are cut first: an image cannot be graded, and a `#fragment` or
    a file name in one is not a colour."""
    value = re.sub(r"url\([^)]*\)", "url()", value)
    out, rest, at = [], "", 0
    for start, end, inner in colour_mixes(value):
        mixed = mix_colour(inner)
        if mixed is None:
            continue
        out.append((value[start:end],) + mixed)
        rest += value[at:start] + " "
        at = end
    value = rest + value[at:]
    for m in HEX_RE.finditer(value):
        h = m.group(1).lower()
        if len(h) in (3, 4):
            h = "".join(c * 2 for c in h)
        alpha = int(h[6:8], 16) / 255 if len(h) == 8 else 1.0
        out.append((m.group(0),) + tuple(int(h[i:i + 2], 16) for i in (0, 2, 4)) + (alpha,))
    for m in RGB_RE.finditer(value):
        ch = parse_rgb_channels(m.group(1))
        if ch:
            out.append((m.group(0),) + ch)
    for word in re.findall(r"(?<![-#\w])([a-zA-Z]+)(?![-\w(])", value):
        if word.lower() in DARK_NAMED:
            h = DARK_NAMED[word.lower()]
            out.append((word,) + tuple(int(h[i:i + 2], 16) for i in (1, 3, 5)) + (1.0,))
    return out


def drop_fallbacks(value, defined):
    """`value` with the fallback cut out of every `var(--x, fallback)` whose
    `--x` is in `defined`.  Parentheses are balanced by hand because a
    fallback can itself be a function (`var(--x, rgba(0, 0, 0, .5))`)."""
    out, i = [], 0
    for m in VAR_READ_RE.finditer(value):
        if m.group(1) not in defined or m.start() < i:
            continue
        depth, j = 1, value.index("(", m.start()) + 1
        while j < len(value) and depth:
            depth += {"(": 1, ")": -1}.get(value[j], 0)
            j += 1
        out.append(value[i:m.start()] + f"var({m.group(1)})")
        i = j
    return "".join(out) + value[i:]


def composite(r, g, b, alpha, ground_hex):
    """Source-over blend of a colour on `ground_hex`, as the browser paints
    it, rounded to an opaque #rrggbb."""
    gr, gg, gb = (int(ground_hex[i:i + 2], 16) for i in (1, 3, 5))
    mix = [round(c * alpha + d * (1 - alpha)) for c, d in ((r, gr), (g, gg), (b, gb))]
    return "#" + "".join(f"{c:02x}" for c in mix)


def dark_grounds(decls, page_ground):
    """Every dark colour among the sheet's background declarations — and the
    custom properties they read — as a dict with the declaration's
    `selector`, `prop`, `value`, its `occurrence` (how many declarations of
    that property on that selector came before it, for pairing with the
    other sheet), the colour's `index` within the value, its `spelling`, the
    hex it `painted` on `page_ground`, and that hex's `lum`inance."""
    read_vars = {v for _, p, val, _ in decls if p in BACKGROUND_PROPS
                 for v in VAR_READ_RE.findall(val)}
    # A custom property defined on `:root` reaches every element, so a
    # `var()` fallback for it never paints; its `:root` value is graded
    # instead, as a property a background reads.
    on_root = {p for s, p, _, _ in decls if s == ":root" and p.startswith("--")}
    seen = {}
    out = []
    for selector, prop, value, _ in decls:
        if prop not in BACKGROUND_PROPS and prop not in read_vars:
            continue
        occurrence = seen.get((selector, prop), 0)
        seen[(selector, prop)] = occurrence + 1
        for index, (spelling, r, g, b, alpha) in enumerate(
                colours_in(drop_fallbacks(value, on_root))):
            painted = composite(r, g, b, alpha, page_ground)
            lum = luminance(painted)
            if lum < DARK_LUMINANCE:
                out.append(dict(selector=selector, prop=prop, value=value,
                                occurrence=occurrence, index=index, spelling=spelling,
                                rgba=(r, g, b, alpha), painted=painted, lum=lum))
    return out


def follows_mode(ground, dark_decls, tokens):
    """The design tokens whose Light value `ground`'s colour is, provided the
    DARK sheet does not paint that same colour at the same place (the same
    colour of the same declaration, or no such declaration at all); else an
    empty list.  Several tokens can share a value, and the compiled sheet
    does not say which one the source named, so all are returned.

    Such a colour is dark in the light sheet because the design system made
    that token's Light value dark: it is ink, not ground.  Examples are an
    icon painted through a mask (``colors-ui-icon-primary-default``, Light
    ``#353430``), a hairline or a progress sweep in a text colour
    (``colors-ui-text-primary-label``), and the call tree's trace lines.
    It comes from the generator's Light mode, which is what this check asks
    of every colour; whether the token suits its role is a design-system
    question, not this check's.

    The condition on the dark sheet is what keeps a hard-coded colour out: a
    colour written once for every theme paints the same in both sheets.  A
    declaration the dark sheet does not have at all was written for the
    light mode alone and passes; one it has must paint a different colour
    there.  It does not ask the dark sheet for the token's Dark value,
    because the dark palette still writes hex of its own (the trace lines
    are ``#E8E8E8`` there) and the dark sheets must not change here.

    What this cannot see is the token's ROLE: the compiled sheet does not
    record which variable a value came from.  So the caller also asks the
    rule's SHAPE (``ink_shaped``): a token's dark Light value spread over a
    pane fails there, while one drawn as a mask, a glyph, a line or a dot
    passes."""
    hits = [v for s, p, v, _ in dark_decls if s == ground["selector"] and p == ground["prop"]]
    r, g, b, alpha = ground["rgba"]
    if ground["occurrence"] < len(hits):
        dark_colours = colours_in(hits[ground["occurrence"]])
        # The dark sheet has this declaration: it must paint a colour here,
        # and a different one.  A declaration whose dark value names no
        # colour (an unresolved palette variable, say) proves nothing about
        # where the light colour came from.
        if ground["index"] >= len(dark_colours) or \
                tuple(dark_colours[ground["index"]][1:]) == (r, g, b, alpha):
            return []
    light_hex = "#" + "".join(f"{c:02x}" for c in (r, g, b))
    # `colors-ui-*` first: the chrome's own tokens name the role better in
    # the report than the editor-syntax ones that share their values.
    return sorted((var for var, (tok_dark, tok_light) in tokens.items()
                   if tok_light == light_hex and tok_dark != tok_light),
                  key=lambda v: (not v.startswith("colors-ui-"), v))


def ink_shaped(selector, decls, every_decl=None):
    """Whether the rule for `selector` draws INK rather than a ground: it
    paints through a mask (``mask`` / ``mask-*``, with or without the
    ``-webkit-`` prefix, unless the rule sets its mask to ``none``), or draws an image over its fill (a non-``none``
    ``background-image`` naming no colour: the slider handle's grip glyph), or
    its ``width`` or ``height`` is at most ``INK_MAX_SIDE`` — a line or a dot.

    A design token's Light value passes ``follows_mode`` whatever its role,
    so a text token painting a whole pane would pass there; this is what
    stops it.  A custom property has no shape of its own, so a dark Light
    value read through ``var()`` passes only when every rule that reads it
    into a background is ink-shaped (``read_as_ink``); otherwise give it a
    ground token, or move the colour into the rule that draws the ink.
    `inline-size` / `block-size` count as `width` / `height`, and a side
    written as `var(--x)` counts when every definition of `--x` is that
    small (``side_is_ink``).  `every_decl` is the whole sheet when `decls`
    holds only the rule's own declarations (``ink_rules``); a `var()` side
    is looked up there."""
    sheet = decls if every_decl is None else every_decl
    mask_off = any(s == selector and p in MASK_PROPS and v.strip().lower() == "none"
                   for s, p, v, _ in decls)
    for s, p, v, _ in decls:
        if s != selector:
            continue
        bare = p[len("-webkit-"):] if p.startswith("-webkit-") else p
        if (bare == "mask" or bare.startswith("mask-")) and not mask_off:
            return True
        if p == "background-image" and v.strip().lower() != "none" and not colours_in(v) \
                and not re.search(r"gradient\(", v, re.I):
            return True
        if p in ("width", "height", "inline-size", "block-size") and \
                side_is_ink(v, sheet):
            return True
    return False


# The pseudo-elements a selector written in CSS 2's one-colon form can name.
LEGACY_PSEUDO_ELEMENTS = ("before", "after", "first-line", "first-letter")
ID_OR_CLASS_RE = re.compile(r"[.#][-a-zA-Z0-9_]+")
# A state rule that declares one of these with `none` takes the ink's shape
# away (`mask: none` paints the element's whole box).
MASK_PROPS = ("mask", "mask-image", "-webkit-mask", "-webkit-mask-image")


def pseudo_element(compound):
    """The pseudo-element `compound` draws (`before`, `-webkit-scrollbar-
    thumb`, ...), or None for the element itself."""
    m = re.search(r"::([-a-zA-Z0-9_]+)", compound)
    if m:
        return m.group(1).lower()
    m = re.search(r"(?<!:):(" + "|".join(LEGACY_PSEUDO_ELEMENTS) + r")(?![-\w])", compound)
    return m.group(1).lower() if m else None


def compound_names(selector):
    """(the classes and ids of `selector`'s last compound, those of the whole
    selector, the last compound's pseudo-element), pseudo-classes and their
    arguments cut (`:not(.lm_active)`, `:has(...)` name no class the element
    has)."""
    parts = split_compounds(selector)
    if not parts:
        return frozenset(), frozenset(), None
    last = parts[-1][1]
    every = frozenset(n for _, p in parts for n in ID_OR_CLASS_RE.findall(strip_pseudo(p)))
    return frozenset(ID_OR_CLASS_RE.findall(strip_pseudo(last))), every, pseudo_element(last)


_INK_RULES = {}


def ink_rules(decls):
    """Every selector of `decls` that ``ink_shaped`` draws as ink, as
    (last-compound names, all names, pseudo-element), computed once per
    sheet."""
    key = id(decls)
    if key not in _INK_RULES:
        own = {}
        for d in decls:
            own.setdefault(d[0], []).append(d)
        _INK_RULES[key] = (decls, [compound_names(s) for s, rows in own.items()
                                   if ink_shaped(s, rows, decls)])
    return _INK_RULES[key][1]


def ink_state_of(selector, decls):
    """Whether the rule for `selector` is a STATE of an ink rule: it recolours
    an element that another rule draws through a mask, a glyph or a line
    (``ink_shaped``), but carries no shape of its own — a `:hover`, a
    `:focus-visible`, an `.open`, an ancestor's `:hover`.  The shape is on
    the base rule, and `ink_shaped` looks only at the exact selector.

    It is the same element when the base rule's last compound names a subset
    of the classes and ids of this one's last compound, both draw the same
    pseudo-element (the `::before` that carries a mask, not the button under
    it), and every class and id the base rule names anywhere is named here
    too (so `.toolbar .icon` does not lend its mask to `.panel .icon`);
    pseudo-classes and their arguments are ignored.  A state rule that sets
    a mask to `none` paints its whole box and is not ink.  The legend swatch
    whose line comes from a different class on the same element cannot be
    seen this way; it is in ``INK_BY_ROLE``."""
    if any(s == selector and p in MASK_PROPS and v.strip().lower() == "none"
           for s, p, v, _ in decls):
        return False  # its own mask is off: it paints its whole box
    last, every, element = compound_names(selector)
    for base_last, base_every, base_element in ink_rules(decls):
        if base_element == element and base_last and base_last <= last and \
                base_every <= every:
            return True
    return False


def side_is_ink(value, decls):
    """Whether a `width` / `height` (or its logical twin) `value` is at most
    ``INK_MAX_SIDE``: a length, or a `var(--x)` every definition of which in
    the sheet is such a length.  Every definition, because the compiled
    sheet does not say which one reaches the element (the checkmark's
    `--ct-checkmark-minus-height` is 0.125em wherever it is set)."""
    m = INK_SIDE_RE.fullmatch(value.strip())
    if m:
        return float(m.group(1)) <= INK_MAX_SIDE[m.group(2)]
    m = re.fullmatch(r"var\(\s*(--[-a-zA-Z0-9_]+)\s*\)", value.strip())
    if not m:
        return False
    defs = [v for _, p, v, _ in decls if p == m.group(1)]
    return bool(defs) and all(INK_SIDE_RE.fullmatch(v.strip()) and
                              side_is_ink(v, decls) for v in defs)


def read_as_ink(prop, decls):
    """Whether custom property `prop` is read into a background only by
    rules shaped like ink (``ink_shaped``): then it is an ink colour carried
    in a variable (the checkmark's `--ct-checkmark-icon`, which draws both
    the tick's strokes and the indeterminate dash), not a ground."""
    readers = {s for s, p, v, _ in decls
               if p in BACKGROUND_PROPS and prop in VAR_READ_RE.findall(v)}
    return bool(readers) and all(ink_shaped(s, decls) for s in readers)


def load_pie_idle_wedges(repo_root, failures):
    """The idle progress pie's wedge rules of PIE_INKS_SHEET, as
    {selector: Light #rrggbb}: each rule whose last compound selector carries
    a `.ah-pie-on-<ground>` class and PIE_IDLE_CLASS and that sets
    PIE_WEDGE_PROP to `by-mode(<Dark>, <Light>)`.  The sheet is Stylus's
    indented syntax as `pieStylesheet` writes it: a selector at column 0, its
    declarations indented under it.  Selectors are whitespace-normalised as
    ``parse_css`` normalises the compiled ones, so the two compare exactly."""
    path = repo_root / PIE_INKS_SHEET
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as e:
        failures.append(f"cannot read the pie-ink sheet {PIE_INKS_SHEET}: {e}")
        return {}
    if not text.startswith(PIE_INKS_GENERATED):
        failures.append(f"{PIE_INKS_SHEET} no longer starts with `{PIE_INKS_GENERATED}`: "
                        f"the idle pie wedge's role is recognised only in the generated sheet")
        return {}
    wedges = {}
    selectors = []
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("//"):
            continue
        if not line[0].isspace():
            selectors = [re.sub(r"\s+", " ", s).strip() for s in line.split(",") if s.strip()]
            continue
        prop, _, value = line.strip().partition(":")
        if prop.strip() != PIE_WEDGE_PROP:
            continue
        for selector in selectors:
            classes = CLASS_RE.findall(selector.split(" ")[-1])
            if PIE_IDLE_CLASS not in classes or \
                    not any(PIE_GROUND_CLASS_RE.fullmatch(c) for c in classes):
                continue
            m = BY_MODE_RE.fullmatch(value.strip())
            light = norm_hex(m.group(2)) if m else None
            if not light:
                failures.append(f"{PIE_INKS_SHEET}: `{selector} {{ {PIE_WEDGE_PROP}: "
                                f"{value.strip()} }}` is not `by-mode(<Dark>, <Light hex>)`")
                continue
            wedges[selector] = light
    if not wedges:
        failures.append(f"{PIE_INKS_SHEET} sets {PIE_WEDGE_PROP} on no "
                        f"`.ah-pie-on-<ground>{PIE_IDLE_CLASS}` rule: the idle wedge this "
                        f"check recognises there is gone, so drop its recognition")
    return wedges


def check_every_ground(light_decls, dark_decls, tokens, failures, pie_idle_wedges):
    """Checks 3 and 4 of the header over the LIGHT sheet's declarations.
    `pie_idle_wedges` is ``load_pie_idle_wedges``'s map."""
    page_ground = norm_hex(winning(light_decls, "body", "background-color"))
    if not page_ground:
        failures.append("light `body` has no opaque hex background-color to composite "
                        "translucent grounds over")
        return
    dark = dark_grounds(light_decls, page_ground)
    allowed, inked, offending = [], [], []
    for d in dark:
        if d["selector"] in MODE_INDEPENDENT:
            allowed.append(d)
            continue
        if d["selector"] in INK_BY_ROLE:
            INK_BY_ROLE_HITS.add(d["selector"])
            print(f"  ok   light {d['selector']} {{ {d['prop']}: {d['spelling']} }} dark by role "
                  f"({INK_BY_ROLE[d['selector']]})")
            continue
        if d["prop"] == PIE_WEDGE_PROP and \
                pie_idle_wedges.get(d["selector"]) == d["painted"]:
            PIE_IDLE_WEDGE_HITS.add(d["selector"])
            print(f"  ok   light {d['selector']} {{ {d['prop']}: {d['spelling']} }} dark by role "
                  f"({PIE_IDLE_WEDGE_ROLE})")
            continue
        candidates = follows_mode(d, dark_decls, tokens)
        if candidates and (ink_shaped(d["selector"], light_decls) or
                           ink_state_of(d["selector"], light_decls) or
                           (d["prop"].startswith("--") and read_as_ink(d["prop"], light_decls))):
            inked.append((d, candidates))
        else:
            offending.append((d, candidates))
    for d, candidates in offending:
        shown = d["spelling"]
        if d["painted"] != norm_hex(shown):
            shown += f" (paints {d['painted']} on the window ground)"
        why = ""
        if candidates:
            why = (f"; it is the Light value of {candidates[0]}, but the rule is not "
                   f"shaped like ink (no mask or glyph image, no side of a line or a dot), "
                   f"so it paints a ground")
        failures.append(
            f"light stylesheet paints `{d['selector']} {{ {d['prop']}: {d['value']} }}` dark: "
            f"{shown}, luminance {d['lum']:.3f} < {DARK_LUMINANCE}{why}")
    for selector, reason in MODE_INDEPENDENT.items():
        if not any(s == selector for s, _, _, _ in light_decls):
            failures.append(f"MODE_INDEPENDENT lists `{selector}` ({reason}), which no "
                            f"longer appears in the light stylesheet: drop the entry")
        elif not any(d["selector"] == selector for d in allowed):
            failures.append(f"MODE_INDEPENDENT lists `{selector}` ({reason}), which no "
                            f"longer paints a dark ground in the light stylesheet: "
                            f"drop the entry")
    for d, candidates in inked:
        names = " / ".join(candidates[:3]) + (" / ..." if len(candidates) > 3 else "")
        print(f"  ok   light {d['selector']} {{ {d['prop']}: {d['spelling']} }} is the Light "
              f"value of {names} (ink that follows the mode, not a ground)")
    for d in allowed:
        print(f"  ok   light {d['selector']} {{ {d['prop']}: {d['spelling']} }} dark on purpose "
              f"({MODE_INDEPENDENT[d['selector']]})")
    if not offending:
        print(f"  ok   light: no other background paints darker than luminance "
              f"{DARK_LUMINANCE} on the window ground {page_ground}")


def split_compounds(selector):
    """`selector` cut at its top-level combinators, as a list of
    (combinator, compound): the first combinator is ``""``, a descendant one
    is ``" "``.  Brackets and parentheses are respected, so
    ``[data-x="a b"]`` and ``:not(.a .b)`` stay whole."""
    out, buf, depth, comb, i = [], "", 0, "", 0
    while i < len(selector):
        c = selector[i]
        if c in "[(":
            depth += 1
        elif c in "])":
            depth -= 1
        if depth == 0 and c in " >+~":
            # Collapse a run of whitespace and at most one explicit combinator.
            j, seen = i, " "
            while j < len(selector) and selector[j] in " >+~":
                if selector[j] != " ":
                    seen = selector[j]
                j += 1
            if buf:
                out.append((comb, buf))
                buf = ""
            comb, i = seen, j
            continue
        buf += c
        i += 1
    if buf:
        out.append((comb, buf))
    return out


def strip_pseudo(compound):
    """`compound` without its pseudo-classes and pseudo-elements: the element
    a `:hover`, a `::placeholder` or an `::after` belongs to."""
    out, depth, i = "", 0, 0
    while i < len(compound):
        c = compound[i]
        if c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
        if c == ":" and depth == 0:
            # Skip `:name`, `::name` and a balanced `(...)` argument.
            i += 1
            while i < len(compound) and compound[i] == ":":
                i += 1
            while i < len(compound) and (compound[i].isalnum() or compound[i] in "-_"):
                i += 1
            if i < len(compound) and compound[i] == "(":
                d = 0
                while i < len(compound):
                    d += {"(": 1, ")": -1}.get(compound[i], 0)
                    i += 1
                    if d == 0:
                        break
            continue
        out += c
        i += 1
    return out


def ground_layers(selector):
    """The selectors whose background can lie under what `selector` paints,
    nearest first, as (selector, same_element) pairs.

    The element itself comes first (its own selector, then that selector with
    the last compound's pseudo-classes cut, so a `:hover` or a
    `::placeholder` sits on its element's ground), then each ancestor the
    selector names, innermost first.  A compound reached through `+` or `~` is
    a sibling, not an ancestor, so it is skipped.  The compiled sheet does not
    know the DOM beyond what a selector says, so an ancestor the selector does
    not name cannot be found; the window ground stands for it."""
    parts = split_compounds(selector)
    out, seen = [], set()

    def add(sel, same):
        if sel and sel not in seen:
            seen.add(sel)
            out.append((sel, same))

    for n in range(len(parts), 0, -1):
        same = n == len(parts)
        if not same and parts[n][0] in "+~":
            continue
        prefix = parts[:n]
        text = "".join((c if k else "") + p for k, (c, p) in enumerate(prefix)).strip()
        add(text, same)
        last = strip_pseudo(prefix[-1][1])
        if last:
            text = "".join((c if k else "") + p for k, (c, p) in enumerate(prefix[:-1] + [(prefix[-1][0], last)])).strip()
            add(text, same)
    return out


def resolve_vars(value, context, root, depth=0):
    """`value` with each `var(--x, fallback)` replaced by the value `--x`
    takes for the element: its definition on the nearest of the `context`
    selectors (the element and its ancestors, nearest first, as
    ``ground_layers`` lists them), else on `:root`, else the fallback.
    Definitions are themselves resolved, to a bounded depth (a cycle is
    invalid CSS and resolves to nothing)."""
    if depth > 8:
        return ""
    out, i = [], 0
    for m in VAR_READ_RE.finditer(value):
        if m.start() < i:
            continue
        open_at = value.index("(", m.start())
        d, j = 1, open_at + 1
        while j < len(value) and d:
            d += {"(": 1, ")": -1}.get(value[j], 0)
            j += 1
        inner = value[open_at + 1:j - 1]
        fallback = inner.split(",", 1)[1].strip() if "," in inner else ""
        name = m.group(1)
        defined = next((v for sel in context for s, p, v, _ in reversed(sel) if p == name), None)
        if defined is None:
            defined = root.get(name)
        out.append(value[i:m.start()])
        out.append(resolve_vars(defined if defined is not None else fallback,
                                context, root, depth + 1))
        i = j
    return "".join(out) + value[i:]


def foreground_ground(selector, decls_by_sel, root, page_ground, sits_on, edge):
    """The opaque colour the foreground of `selector` sits on, the selector
    that painted it (``"body"`` for the window ground), the `sits_on`
    entries the walk went through, and the MODE_INDEPENDENT surface among
    the layers that painted it (None when there is none).

    Walk ``ground_layers`` outward and take each layer's winning `background`
    / `background-color` colour (a gradient by its first stop; `transparent`,
    `none` and images paint nothing knowable and are passed over) until one is
    opaque; translucent layers are composited, outermost first, over it or
    over the window ground.  An `edge` (a border, an outline, a column rule)
    is drawn at the element's boundary and has to read against what
    surrounds the element, so the element's own fill is skipped for it.  A
    layer listed in `sits_on` continues the walk at the surface named there
    (see ``SITS_ON``)."""
    layers, painted_by, via, media = [], "body", [], None
    queue = list(ground_layers(selector))
    visited = set()
    while queue:
        sel, same = queue.pop(0)
        if sel in visited:
            continue
        visited.add(sel)
        own = [] if edge and same else decls_by_sel.get(sel, [])
        bg = [(v, imp) for s, p, v, imp in own if p in ("background", "background-color")]
        colour = None
        if bg:
            important = [v for v, imp in bg if imp]
            value = important[-1] if important else bg[-1][0]
            context = [decls_by_sel.get(s, []) for s, _ in ground_layers(sel)]
            found = colours_in(resolve_vars(value, context, root))
            if found:
                colour = found[0][1:]
        if colour:
            layers.append(colour)
            painted_by = sel if len(layers) == 1 else painted_by
            if sel in MODE_INDEPENDENT and media is None:
                media = sel
            if colour[3] >= 1.0:
                break
        if sel in sits_on:
            via.append(sel)
            queue = [(sits_on[sel], False)] + [(s, False) for s, _ in ground_layers(sits_on[sel])]
    ground = page_ground
    for r, g, b, alpha in reversed(layers):
        ground = composite(r, g, b, alpha, ground)
    return ground, painted_by, via, media


def role_tokens(colour_hex, prop, tokens, on_surface):
    """The design tokens of the property's ROLE that paint `colour_hex` in
    BOTH modes: `colors-ui-border-*` for an edge, `colors-ui-text-*` and
    `colors-ui-icon-*` for text.  The design system chose that colour for the
    role in its Light mode too (`border/information` is #93c5fd in each), so
    a rule that paints it in both sheets follows the mode; whether the colour
    suits the role is the design system's question, not this check's.

    The compiled sheet does not record which variable a value came from, so
    a hard-coded colour that equals such a token passes as well: it IS the
    design system's Light colour for that role.  The tokens meant for ink on
    a coloured surface (`*-on-color*`, `*-on-action*`, `border/contrast`)
    count only `on_surface`: when the rule's ground is one the design system
    made for them, the Light value of a `surface/action/*`,
    `surface/alert/*` or `surface/on-color/*` token (other than the window
    ground's own colour).  On any other ground they are pale by design:
    #fca5a5 error text on a pale pink hover, 1.26:1.  A custom property
    takes the tokens of either role, since its readers may draw an edge or
    text."""
    edge, custom = is_edge(prop), prop.startswith("--")
    out = []
    for var, (dark, light) in tokens.items():
        if dark != light or light != colour_hex:
            continue
        is_border = var.startswith("colors-ui-border-")
        is_text = var.startswith(("colors-ui-text-", "colors-ui-icon-"))
        # A custom property may be read as either (`--ct-checkmark-border-error`
        # is a border), so either role's tokens count for it.
        if not (is_border if edge else (is_border or is_text) if custom else is_text):
            continue
        if re.search(r"-on-(color|action)|-contrast", var) and not on_surface:
            continue
        out.append(var)
    return sorted(out)


def is_edge(prop):
    return bool(re.match(r"(border|outline|column-rule)", prop))


# Token families that name a GROUND (a surface, a separator, the editor's own
# ground or selection), never ink.  Text painted in one of these follows the
# mode only in the sense that a ground does: `colors-ui-surface-input-default`
# as text is the window ground's colour on the window ground.
GROUND_TOKEN_PREFIXES = ("colors-ui-surface-", "colors-ui-border-", "colors-ui-divider-",
                         "colors-editor-surface-", "colors-editor-action-",
                         "editor-theme-ground", "editor-theme-selection",
                         "editor-theme-executionline")


def fit_for_role(names, prop, on_surface):
    """The tokens among `names` (those ``follows_mode`` found for a
    foreground's colour) that may paint it in its ROLE.  ``follows_mode``
    cannot see the role, as check 4 cannot, and check 4 answers that with the
    rule's shape; a foreground's role is its property instead:

    - TEXT (`color`, `caret-color`, `text-decoration`) is not painted in a
      ground token: a surface, border or divider token's Light value as text
      is pale by design.  An EDGE keeps every name, because a border drawn
      in a surface colour is a CSS idiom for a ground (a tooltip's arrow
      triangle, a scrollbar thumb's inset, a knock-out ring around a dot);
      so does a custom property, whose readers may be either.
    - The tokens for ink on a coloured surface (`*-on-color*`,
      `*-on-action*`, `border/contrast`) count only `on_surface`, as in
      ``role_tokens``: on the bare window ground they are pale by design.

    Without this, a pale colour passed whenever ANY token had it as its
    Light value: `.recent-trace`'s `text/warning/on-color` (#fdba74, 1.56:1
    on the window ground) and a dropdown's text in `surface/input/default`
    (1.03:1) both did."""
    text = not is_edge(prop) and not prop.startswith("--")
    out = []
    for var in names:
        if text and var.startswith(GROUND_TOKEN_PREFIXES):
            continue
        if re.search(r"-on-(color|action)|-contrast", var) and not on_surface:
            continue
        out.append(var)
    return out


def pale_foregrounds(light_decls, dark_decls, tokens, page_ground):
    """Check 5 of the header.  Returns (offending, followed, on_media,
    unused_sits_on, unrendered): the pale colours that fail, those that pass
    because they follow the mode, those that pass on a SITS_ON or
    MODE_INDEPENDENT surface, the SITS_ON entries that no longer change any
    verdict, and the pale colours of ``UNRENDERED`` rules."""
    decls_by_sel = {}
    for d in light_decls:
        decls_by_sel.setdefault(d[0], []).append(d)
    root = {p: v for s, p, v, _ in light_decls if s == ":root" and p.startswith("--")}
    read_vars = {v for _, p, val, _ in light_decls if FOREGROUND_PROP_RE.fullmatch(p)
                 for v in VAR_READ_RE.findall(val)}
    on_root = set(root)
    seen, offending, followed, on_media = {}, [], [], []
    sits_on_used, unrendered = set(), []
    # The grounds the design system made for on-colour ink: the Light values
    # of its action, alert and on-colour surfaces, less the window ground's
    # own colour (`surface/on-color/secondary` is #f8f6f2 in Light).
    coloured_surfaces = {light for var, (_, light) in tokens.items()
                         if var.startswith(("colors-ui-surface-action-",
                                            "colors-ui-surface-alert-",
                                            "colors-ui-surface-on-color-"))} - {page_ground}
    for selector, prop, value, _ in light_decls:
        if not FOREGROUND_PROP_RE.fullmatch(prop) and prop not in read_vars:
            continue
        occurrence = seen.get((selector, prop), 0)
        seen[(selector, prop)] = occurrence + 1
        # A custom property is graded where it is defined, as text would be
        # (it has no edge of its own); the readers are graded as well.
        edge = is_edge(prop)
        ground, painted_by, listed, media = foreground_ground(
            selector, decls_by_sel, root, page_ground, SITS_ON, edge)
        plain_ground = foreground_ground(selector, decls_by_sel, root, page_ground,
                                         {}, edge)[0] if listed else None
        for index, (spelling, r, g, b, alpha) in enumerate(
                colours_in(drop_fallbacks(value, on_root))):
            painted = composite(r, g, b, alpha, ground)
            ratio = contrast(painted, ground)
            plain_fails = plain_ground is not None and contrast(
                composite(r, g, b, alpha, plain_ground), plain_ground) < MIN_FOREGROUND_CONTRAST
            if ratio >= MIN_FOREGROUND_CONTRAST or media:
                # Readable on its real surface, or drawn on a surface that is
                # dark in both modes (MODE_INDEPENDENT), whose foregrounds the
                # light theme does not change and this check does not grade.
                if plain_fails:
                    sits_on_used.update(listed)
                if plain_fails or (media and ratio < MIN_FOREGROUND_CONTRAST):
                    on_media.append((selector, prop, spelling, painted_by, ratio, media))
                continue
            hit = dict(selector=selector, prop=prop, value=value, occurrence=occurrence,
                       index=index, spelling=spelling, rgba=(r, g, b, alpha),
                       ground=ground, painted_by=painted_by, ratio=ratio)
            opaque_hex = "#" + "".join(f"{c:02x}" for c in (r, g, b))
            names = []
            if alpha >= 1.0:
                on_surface = ground in coloured_surfaces
                names = fit_for_role(follows_mode(hit, dark_decls, tokens), prop,
                                     on_surface) or \
                    role_tokens(opaque_hex, prop, tokens, on_surface)
            if names:
                followed.append((hit, names))
            elif selector in UNRENDERED:
                unrendered.append(hit)
            elif selector in INK_BY_ROLE:
                INK_BY_ROLE_HITS.add(selector)
                print(f"  ok   light {selector} {{ {prop}: {spelling} }} is {ratio:.2f}:1 on "
                      f"{ground}, pale by role ({INK_BY_ROLE[selector]})")
            else:
                offending.append(hit)
    unused = [s for s in SITS_ON if s not in sits_on_used]
    return offending, followed, on_media, unused, unrendered


def check_every_foreground(light_decls, dark_decls, tokens, failures, repo_root):
    """Check 5 of the header over the LIGHT sheet's declarations."""
    page_ground = norm_hex(winning(light_decls, "body", "background-color"))
    if not page_ground:
        return  # check_every_ground has already failed on this
    offending, followed, on_media, unused, unrendered = pale_foregrounds(
        light_decls, dark_decls, tokens, page_ground)
    footer_guard = (repo_root / "src/tests/gui/page-objects/status-footer-contrast.ts"
                    ).read_text(encoding="utf-8")
    for selector, identifier in UNRENDERED.items():
        if f'identifier: "{identifier}"' not in footer_guard:
            failures.append(f"UNRENDERED lists `{selector}`, but `{identifier}` is no longer "
                            f"in UNREACHABLE_SELECTORS: grade it, or drop the entry")
        elif not any(h["selector"] == selector for h in unrendered):
            failures.append(f"UNRENDERED lists `{selector}`, which no longer appears in the "
                            f"light stylesheet or no longer paints a pale colour: drop the entry")
    for h in unrendered:
        print(f"  ok   light {h['selector']} {{ {h['prop']}: {h['spelling']} }} is "
              f"{h['ratio']:.2f}:1 on {h['ground']}, but nothing renders it (UNRENDERED)")
    for h in offending:
        where = "the window ground" if h["painted_by"] == "body" else \
            f"the ground `{h['painted_by']}` paints"
        shown = h["spelling"]
        if h["rgba"][3] < 1.0:
            shown += f" (paints {composite(*h['rgba'], h['ground'])})"
        failures.append(
            f"light stylesheet paints `{h['selector']} {{ {h['prop']}: {h['value']} }}` pale: "
            f"{shown} on {h['ground']}, {where}, is {h['ratio']:.2f}:1 < "
            f"{MIN_FOREGROUND_CONTRAST}:1 — a colour written for the dark ground; give it "
            f"the design token of its role in the light mode")
    for selector in unused:
        if not any(s == selector for s, _, _, _ in light_decls):
            failures.append(f"SITS_ON lists `{selector}`, which no longer appears in the "
                            f"light stylesheet: drop the entry")
        else:
            failures.append(f"SITS_ON lists `{selector}` ({SITS_ON[selector]}), but no "
                            f"foreground under it needs that surface to read: drop the entry")
    for h, names in followed:
        shown = " / ".join(names[:3]) + (" / ..." if len(names) > 3 else "")
        print(f"  ok   light {h['selector']} {{ {h['prop']}: {h['spelling']} }} is "
              f"{h['ratio']:.2f}:1 on {h['ground']}, but it is the Light value of {shown} "
              f"(follows the mode)")
    for selector, prop, spelling, painted_by, ratio, media in on_media:
        where = f"`{painted_by}`" + (f", over the media surface `{media}`"
                                     if media and media != painted_by else "")
        verdict = "reads" if ratio >= MIN_FOREGROUND_CONTRAST else \
            "is dark in both modes and not graded:"
        print(f"  ok   light {selector} {{ {prop}: {spelling} }} {verdict} {ratio:.2f}:1 on "
              f"{where}")
    if not offending:
        print(f"  ok   light: no other foreground reads below {MIN_FOREGROUND_CONTRAST}:1 "
              f"on its ground")


def check_transparent_grounds(sheets, failures):
    """Each TRANSPARENT_GROUNDS rule paints `transparent` in both sheets."""
    for selector, prop, what in TRANSPARENT_GROUNDS:
        for mode in ("dark", "light"):
            got = winning(sheets[mode], selector, prop)
            if got != "transparent":
                failures.append(f"{mode} stylesheet paints {what} (`{selector} {{ {prop} }}`) "
                                f"{got!s}, not transparent: the ground under it no longer "
                                f"shows through")
            else:
                print(f"  ok   {mode:5} {selector} {{ {prop}: transparent }}  ({what})")


def check_watch_colours(sheets, tokens, failures):
    """Require each shipped watch declaration, in its role's colour per mode."""
    for selector, prop, token, dark in WATCH_COLOURS:
        if token not in tokens:
            failures.append(f"{token} is not a mapped colour token in design_tokens.nim")
            continue
        for mode, want in (("dark", dark), ("light", tokens[token][1])):
            got = winning(sheets[mode], selector, prop)
            # Stylus retains the border shorthand; its final word is its
            # colour. Missing declarations stay None and fail explicitly.
            colour = got.split()[-1] if got and prop == "border" else got
            if norm_hex(colour) != want:
                failures.append(
                    f"{mode} watch colour `{selector} {{ {prop} }}` is {got!s}, "
                    f"expected {want} ({token} in Light, existing colour in Dark)")
            else:
                print(f"  ok   {mode:5} watch {selector} {{ {prop}: {want} }}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo-root", required=True, type=Path)
    ap.add_argument("--light", required=True, type=Path)
    ap.add_argument("--dark", required=True, type=Path)
    args = ap.parse_args()

    tokens = load_tokens(args.repo_root / "src/frontend/styles/generated/design_tokens.nim")
    sheets = {}
    for name, path in (("dark", args.dark), ("light", args.light)):
        text = path.read_text(encoding="utf-8")
        if not text.strip():
            raise SystemExit(f"FAIL: {path} is empty — nothing to grade")
        sheets[name] = parse_css(text)

    failures = []
    for selector, prop, var, what in GROUNDS:
        if var not in tokens:
            failures.append(f"{var} is not a mapped colour token in design_tokens.nim")
            continue
        dark_hex, light_hex = tokens[var]
        for mode, want in (("dark", dark_hex), ("light", light_hex)):
            got = winning(sheets[mode], selector, prop)
            got_hex = norm_hex(got)
            if got_hex == want:
                print(f"  ok   {mode:5} {selector} {{ {prop}: {want} }}  ({var}, {what})")
                continue
            why = ""
            if mode == "light" and got_hex == dark_hex:
                why = f" — the token's DARK value; its Light value is {light_hex}"
            failures.append(
                f"{mode} stylesheet paints {what} (`{selector} {{ {prop} }}`) "
                f"{got!s}, not {var}'s {mode.capitalize()} value {want}{why}")

    check_transparent_grounds(sheets, failures)
    check_watch_colours(sheets, tokens, failures)

    # The editor's ground: Monaco transparent over its pane, the pane's ground
    # under the light theme's default text.
    surface = winning(sheets["light"], MONACO_SURFACE_SELECTOR, "background-color")
    if surface != "transparent":
        failures.append(
            f"light stylesheet paints `{MONACO_SURFACE_SELECTOR}` {surface!s}, not transparent: "
            f"the editor's ground is no longer the panel ground this check grades")
    theme = json.loads((args.repo_root / "src/public/third_party/monaco-themes/themes/"
                        "customThemes/json/codetracerWhite.json").read_text(encoding="utf-8"))
    default_rule = next((r for r in theme.get("rules", []) if r.get("token", None) == ""), None)
    ground = norm_hex(winning(sheets["light"], EDITOR_GROUND_SELECTOR, "background-color"))
    text_hex = norm_hex("#" + str(default_rule.get("foreground", "")).lstrip("#")) if default_rule else None
    if not text_hex:
        failures.append("codetracerWhite.json has no opaque default ('') token rule foreground")
    elif not ground:
        failures.append(f"light `{EDITOR_GROUND_SELECTOR}` has no hex ground to grade text against")
    else:
        ratio = contrast(text_hex, ground)
        verdict = "ok  " if ratio >= MIN_TEXT_CONTRAST else "FAIL"
        print(f"  {verdict} light editor text {text_hex} on ground {ground}: {ratio:.2f}:1 "
              f"(floor {MIN_TEXT_CONTRAST}:1)")
        if ratio < MIN_TEXT_CONTRAST:
            failures.append(
                f"the light editor's default text {text_hex} on its ground {ground} is "
                f"{ratio:.2f}:1, below {MIN_TEXT_CONTRAST}:1")

    pie_idle_wedges = load_pie_idle_wedges(args.repo_root, failures)
    check_every_ground(sheets["light"], sheets["dark"], tokens, failures, pie_idle_wedges)
    check_every_foreground(sheets["light"], sheets["dark"], tokens, failures, args.repo_root)
    light_selectors = {s for s, _, _, _ in sheets["light"]}
    for selector in sorted(pie_idle_wedges):
        if selector not in light_selectors:
            failures.append(f"{PIE_INKS_SHEET} has the idle pie wedge rule `{selector}`, which "
                            f"the light stylesheet does not: this check's reading of the "
                            f"sheet no longer matches what Stylus compiles")
    if pie_idle_wedges and not PIE_IDLE_WEDGE_HITS:
        failures.append(f"no idle pie wedge of {PIE_INKS_SHEET} paints dark in the light "
                        f"stylesheet any more: drop its recognition ({PIE_IDLE_WEDGE_ROLE})")
    for selector, reason in INK_BY_ROLE.items():
        if not any(s == selector for s, _, _, _ in sheets["light"]):
            failures.append(f"INK_BY_ROLE lists `{selector}` ({reason}), which no longer "
                            f"appears in the light stylesheet: drop the entry")
        elif selector not in INK_BY_ROLE_HITS:
            failures.append(f"INK_BY_ROLE lists `{selector}` ({reason}), which neither paints "
                            f"a dark ground nor a pale foreground in the light stylesheet any "
                            f"more: drop the entry")

    if failures:
        print(f"FAIL: {len(failures)} light-theme ground(s) or foreground(s) wrong:",
              file=sys.stderr)
        for f in failures:
            print(f"  - {f}", file=sys.stderr)
        return 1
    print(f"OK: {len(GROUNDS)} grounds paint their design-token value in each mode, "
          f"the light editor's text is readable, no light background is dark "
          f"but ink from the Light tokens and the {len(MODE_INDEPENDENT)} "
          f"mode-independent media surfaces, and no light foreground is paler than "
          f"{MIN_FOREGROUND_CONTRAST}:1 on its ground but colours that follow the mode")
    return 0


if __name__ == "__main__":
    sys.exit(main())
