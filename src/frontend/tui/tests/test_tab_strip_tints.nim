## test_tab_strip_tints.nim — Tier 1: the focused pane's tab strip is a TINT
## of the unfocused strips, not their inverse.
##
## The defect, as the user met it in `codetracer-tui --edit`: the focused
## pane's strip was painted on the focus ring's colour (ui/border/secondary,
## #3a3a3a in Dark), and its selected tab was dropped back to the window's
## ground (#1b1b1b) — so the focused strip's selected tab was DARKER than its
## other tabs while every unfocused strip's selected tab is LIGHTER than its
## other tabs (#333333 on #1b1b1b). The two strips read as each other turned
## inside out, and which tab was selected flipped meaning with the focus.
##
## The design now (`theme/roles.nim`): the focused strip takes each of its
## parts one step further in the direction the unfocused strip already uses —
## the strip ground's hover tint, a brighter label tier for its other tabs,
## and a selected tab one step beyond the unfocused selected tab. Light mode
## steps the other way (darker), as its selected tab already does. The
## desktop marks the selected tab by lifting it toward the pane's panel
## colour (`.lm_active`, components/golden_layout.styl); none of its strips
## inverts.
##
## What this suite asserts, in both design modes:
##
## * the direction: focused ground vs unfocused ground, focused selected tab
##   vs unfocused selected tab, and selected tab vs its strip, all step the
##   same way as the unfocused selected tab steps off its strip;
## * the selected tab apart from its strip's other tabs by
##   `TabGroundContrastFloor` on the focused strip, and readable labels on the
##   focused strip (4.5:1);
## * on the frame the runtime paints, the focused pane's strip carries the
##   focused roles and exactly one selected tab, the others the unfocused
##   roles, and F6 moves the tint with the focus;
## * every colour rung still draws the selected tab apart from the others and
##   the focused strip apart from an unfocused one, and on the 24-bit and
##   256-colour rungs no strip role is collapsed into its monochrome marks.
##
## The colours a real terminal shows are
## `real_terminal/test_real_editor_navigation_and_tabs.nim`'s.
##
## ## No mocks
##
## The design tokens, the role table and the runtime the binary runs.

import std/[strutils, unicode, unittest]

import codetracer_embed

import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/theme/colour_math
import ../app/theme/degradation
import ../app/theme/palette
import ../app/theme/roles
import ../app/views/shell
import ../app/input/modal_state
import styles/contrast_floors
import styles/generated/design_tokens

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 48

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 40
  F6 = "\x1b[17~"

proc hexOf(role: SemanticRole; mode: DesignMode): string =
  tokenHex(spec(role).bg, mode)

proc lum(role: SemanticRole; mode: DesignMode): float =
  relativeLuminance(parseHexColour(hexOf(role, mode)))

proc ratio(a, b: SemanticRole; mode: DesignMode): float =
  contrastRatio(parseHexColour(hexOf(a, mode)), parseHexColour(hexOf(b, mode)))

proc textRatio(role: SemanticRole; mode: DesignMode): float =
  contrastRatio(parseHexColour(tokenHex(spec(role).fg, mode)),
                parseHexColour(tokenHex(spec(role).bg, mode)))

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc editingRuntime(): TuiRuntime =
  let app = newTuiApp()
  app.projectRoot = "demo"
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  discard app.editSession.openFile("src/main.rs", "fn main() {}\n")
  discard app.editSession.openFile("Cargo.toml", "[package]\n")
  app.fileTree.files = @["Cargo.toml", "src/main.rs"]
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.focus.focusPaneKind(paneEditor)

proc regionOf(screen: ShellScreen; kind: PaneKind): CellArea =
  for region in screen.geometry.projection.regions:
    if region.pane == kind:
      return region.area
  CellArea()

proc stripSpans(screen: ShellScreen; kind: PaneKind):
    seq[tuple[text: string; role: SemanticRole]] =
  ## The styled spans of `kind`'s strip row, inside its region, that carry
  ## text.
  let a = screen.regionOf(kind)
  if a.width <= 0 or a.row >= screen.styledRows.len:
    return
  var c = 0
  for span in screen.styledRows[a.row]:
    let w = span.text.runeLen
    # The divider cell at a strip's edge (`▏`) is not a tab: the focused
    # pane's LEFT divider is drawn on the focused ground (Native-Front-End-
    # Parity.md §2, "the focused pane's edges") whichever region it borders.
    if c + w > a.col and c < a.col + a.width and
       span.text.replace("▏", "").strip.len > 0:
      result.add (span.text, span.style.surface)
    c += w

proc countRole(spans: seq[tuple[text: string; role: SemanticRole]];
               role: SemanticRole): int =
  for s in spans:
    if s.role == role: inc result

suite "the focused strip is a tint of the unfocused one":

  test "every part steps the way the unfocused selected tab steps, in both modes":
    for mode in DesignMode:
      let way = lum(srTabActive, mode) - lum(srTabBar, mode)
      checkpoint($mode & ": strip " & hexOf(srTabBar, mode) & " selected " &
                 hexOf(srTabActive, mode) & " | focused strip " &
                 hexOf(srTabBarFocused, mode) & " selected " &
                 hexOf(srTabActiveFocused, mode))
      ck way != 0.0
      ck (lum(srTabBarFocused, mode) - lum(srTabBar, mode)) * way > 0.0
      ck (lum(srTabActiveFocused, mode) - lum(srTabActive, mode)) * way > 0.0
      ck (lum(srTabActiveFocused, mode) - lum(srTabBarFocused, mode)) * way > 0.0
      # The unfocused strip's other tabs share its ground.
      ck hexOf(srTabInactive, mode) == hexOf(srTabBar, mode)

  test "the selected tab stands apart, and the labels read, on the focused strip":
    for mode in DesignMode:
      let c = ratio(srTabActiveFocused, srTabBarFocused, mode)
      checkpoint($mode & ": selected vs other tabs " &
                 formatFloat(c, ffDecimal, 2) & ", focused vs unfocused ground " &
                 formatFloat(ratio(srTabBarFocused, srTabBar, mode), ffDecimal, 2))
      ck c >= TabGroundContrastFloor
      # The focused strip is told from an unfocused one by its ground too.
      ck ratio(srTabBarFocused, srTabBar, mode) > 1.0
      ck textRatio(srTabBarFocused, mode) >= 4.5
      ck textRatio(srTabActiveFocused, mode) >= 4.5
      # The selected tab keeps the headings foreground and the weight.
      ck spec(srTabActiveFocused).fg == spec(srTabActive).fg

  test "no tab role falls back to its monochrome marks on a colour rung":
    # The collapse guard paints a role that a rung merges with another of its
    # group in its MONOCHROME attributes — the focused strip's underline and
    # italic. On the 24-bit and 256-colour rungs every strip role keeps its
    # own colours (a first cut of the tint shared the session tab's exact
    # foreground and ground, and the whole focused strip came out underlined).
    for mode in DesignMode:
      for rung in [crTrueColor, crAnsi256]:
        var collapsed: seq[SemanticRole] = @[]
        # The unfocused strip's ground and its inactive tabs are ONE
        # appearance by design (`srTabBar`, `srTabInactive`), so the guard
        # already pairs them; the roles here are the ones a strip's focus and
        # selection are told by.
        for r in [srTabActive, srTabBarFocused, srTabActiveFocused,
                  srSessionTab]:
          if CollapsedOnRung[mode][rung][r]: collapsed.add r
        checkpoint($mode & " " & $rung & ": collapsed " & $collapsed)
        ck collapsed.len == 0

  test "every colour rung draws the selected tab and the focused strip apart":
    for depth in [cdTrueColor, cdAnsi256, cdAnsi16, cdMonochrome]:
      let c = TerminalCapabilities(colors: depth)
      let bar = degradeStyle(CellStyle(role: srTabBar, surface: srTabBar), c)
      let active = degradeStyle(CellStyle(role: srTabActive,
                                          surface: srTabActive), c)
      let barF = degradeStyle(CellStyle(role: srTabBarFocused,
                                        surface: srTabBarFocused), c)
      let activeF = degradeStyle(CellStyle(role: srTabActiveFocused,
                                           surface: srTabActiveFocused), c)
      checkpoint($depth)
      ck active != bar
      ck activeF != barF
      ck barF != bar

suite "the painted frame":

  test "the focused pane's strip carries the tint and one selected tab; F6 moves it":
    let rt = editingRuntime()
    var screen = rt.shellScreenOf()
    let editor = screen.stripSpans(paneEditor)
    checkpoint("editor strip " & $editor)
    ck editor.countRole(srTabActiveFocused) == 1
    ck editor.countRole(srTabBarFocused) >= 1
    ck editor.countRole(srTabActive) == 0
    ck editor.countRole(srTabInactive) == 0
    # An unfocused strip: the Files pane's.
    let files = screen.stripSpans(paneFileTree)
    checkpoint("files strip " & $files)
    ck files.countRole(srTabActive) == 1
    ck files.countRole(srTabActiveFocused) == 0
    ck files.countRole(srTabBarFocused) == 0
    # F6: the focus, and the tint with it, leave the editor.
    discard rt.handleToken(F6, 1000)
    screen = rt.shellScreenOf()
    let (has, now) = rt.focus.focusedPane()
    ck has and now != paneEditor
    let after = screen.stripSpans(paneEditor)
    checkpoint("editor strip after F6 " & $after)
    ck after.countRole(srTabActive) == 1
    ck after.countRole(srTabActiveFocused) == 0
    ck after.countRole(srTabBarFocused) == 0
    let moved = screen.stripSpans(now)
    checkpoint($now & " strip " & $moved)
    ck moved.countRole(srTabActiveFocused) == 1

  test "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
