## test_tab_strip_tints.nim — Tier 1: the focused pane is shown by its ACTIVE
## TAB'S ground alone; its tab strip is an unfocused strip's.
##
## The user, 2026-11-30: "Let's try not modifying the background of the tab
## strip when a panel is selected, but rather only the background of the
## active tab." Until then the focused pane's whole strip changed ground (a
## tint of the unfocused one, ui/surface/primary/default-hover) and its other
## tabs changed tier.
##
## The earlier defect still governs the active tab (the user, 2026-11-29): the
## focused strip was painted on the focus ring's colour and its selected tab
## dropped back to the window's ground, so the focused selected tab was DARKER
## than its strip while every unfocused selected tab is LIGHTER — the two read
## as each other inverted. So the focused active tab is a TINT: one step
## beyond the unfocused active tab (ui/surface/primary/tertiary-hover against
## ui/surface/primary/tertiary) in the direction that tab already steps off
## its strip — lighter in Dark, darker in Light.
##
## What this suite asserts, in both design modes:
##
## * the strip: the focused pane's strip ground and inactive tabs are the
##   unfocused strip's roles and colours — no role of the tab group exists
##   for a focused strip's ground;
## * the active tab: the focused one differs from the unfocused one, steps
##   the same way off it as the unfocused active tab steps off its strip,
##   stands off the strip ground by `TabGroundContrastFloor`, keeps a
##   readable label (4.5:1), and keeps the headings foreground;
## * on the frame the runtime paints, the focused pane's strip carries the
##   same ground and inactive-tab roles as an unfocused strip and exactly one
##   focused active tab, and F6 moves that tab's tint with the focus;
## * every colour rung draws the focused active tab apart from the unfocused
##   one and from the strip, and on the 24-bit and 256-colour rungs no tab
##   role is collapsed into its monochrome marks.
##
## The colours a real terminal shows are
## `real_terminal/test_real_editor_navigation_and_tabs.nim`'s.
##
## ## No mocks
##
## The design tokens, the role table and the runtime the binary runs.

import std/[strutils, unicode, unittest]
import ../../../common/assertion_tally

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

proc styleAt(screen: ShellScreen; row, col: int): CellStyle =
  var c = 0
  for span in screen.styledRows[row]:
    let w = span.text.runeLen
    if col >= c and col < c + w:
      return span.style
    c += w
  CellStyle()

proc countRole(spans: seq[tuple[text: string; role: SemanticRole]];
               role: SemanticRole): int =
  for s in spans:
    if s.role == role: inc result

suite "only the focused pane's active tab shows the focus":

  test "the focused active tab is a tint of the unfocused one, in both modes":
    for mode in DesignMode:
      let way = lum(srTabActive, mode) - lum(srTabBar, mode)
      checkpoint($mode & ": strip " & hexOf(srTabBar, mode) & " selected " &
                 hexOf(srTabActive, mode) & " | focused selected " &
                 hexOf(srTabActiveFocused, mode))
      ck way != 0.0
      # NEGATIVE: the focused active tab is not the unfocused one…
      ck hexOf(srTabActiveFocused, mode) != hexOf(srTabActive, mode)
      # …and steps further the same way (a tint, never the inverse).
      ck (lum(srTabActiveFocused, mode) - lum(srTabActive, mode)) * way > 0.0
      ck (lum(srTabActiveFocused, mode) - lum(srTabBar, mode)) * way > 0.0
      # The unfocused strip's other tabs share its ground.
      ck hexOf(srTabInactive, mode) == hexOf(srTabBar, mode)

  test "the focused active tab stands off the strip, and its label reads":
    for mode in DesignMode:
      let c = ratio(srTabActiveFocused, srTabBar, mode)
      checkpoint($mode & ": focused selected vs strip " &
                 formatFloat(c, ffDecimal, 2) & ", vs unfocused selected " &
                 formatFloat(ratio(srTabActiveFocused, srTabActive, mode),
                             ffDecimal, 2))
      ck c >= TabGroundContrastFloor
      ck ratio(srTabActiveFocused, srTabActive, mode) > 1.0
      ck textRatio(srTabActiveFocused, mode) >= 4.5
      # The selected tab keeps the headings foreground and the weight.
      ck spec(srTabActiveFocused).fg == spec(srTabActive).fg
      ck raBold in spec(srTabActiveFocused).attrs

  test "no tab role falls back to its monochrome marks on a colour rung":
    # The collapse guard paints a role that a rung merges with another of its
    # group in its MONOCHROME attributes. On the 24-bit and 256-colour rungs
    # every role a strip's focus and selection are told by keeps its own
    # colours (the unfocused strip's ground and its inactive tabs are ONE
    # appearance by design, so the guard already pairs them).
    for mode in DesignMode:
      for rung in [crTrueColor, crAnsi256]:
        var collapsed: seq[SemanticRole] = @[]
        for r in [srTabActive, srTabActiveFocused, srSessionTab]:
          if CollapsedOnRung[mode][rung][r]: collapsed.add r
        checkpoint($mode & " " & $rung & ": collapsed " & $collapsed)
        ck collapsed.len == 0

  test "every colour rung draws the focused active tab apart":
    for depth in [cdTrueColor, cdAnsi256, cdAnsi16, cdMonochrome]:
      let c = TerminalCapabilities(colors: depth)
      let bar = degradeStyle(CellStyle(role: srTabBar, surface: srTabBar), c)
      let active = degradeStyle(CellStyle(role: srTabActive,
                                          surface: srTabActive), c)
      let activeF = degradeStyle(CellStyle(role: srTabActiveFocused,
                                           surface: srTabActiveFocused), c)
      checkpoint($depth & ": strip " & $bar & " | selected " & $active &
                 " | focused selected " & $activeF)
      ck active != bar
      ck activeF != bar
      ck activeF != active

suite "the painted frame":

  test "the focused strip is an unfocused strip but for its active tab; F6 moves it":
    let rt = editingRuntime()
    var screen = rt.shellScreenOf()
    let editor = screen.stripSpans(paneEditor)
    checkpoint("editor strip " & $editor)
    ck editor.countRole(srTabActiveFocused) == 1
    ck editor.countRole(srTabActive) == 0
    # NEGATIVE: the focused strip's ground (here under the source
    # statement) and any other tab are the unfocused strip's roles —
    # nothing else in the tab group.
    ck editor.countRole(srTabBar) >= 1
    for s in editor:
      check s.role in {srTabBar, srTabInactive, srTabActiveFocused}
    # An unfocused strip: the Files pane's.
    let files = screen.stripSpans(paneFileTree)
    checkpoint("files strip " & $files)
    ck files.countRole(srTabActive) == 1
    ck files.countRole(srTabActiveFocused) == 0
    # The strip's ground, every cell of both strips outside their tabs.
    let ea = screen.regionOf(paneEditor)
    let fa = screen.regionOf(paneFileTree)
    ck screen.styleAt(ea.row, ea.col + ea.width - 1).surface == srTabBar
    ck screen.styleAt(fa.row, fa.col + fa.width - 1).surface == srTabBar
    # F6: the focus, and the tint with it, leave the editor.
    discard rt.handleToken(F6, 1000)
    screen = rt.shellScreenOf()
    let (has, now) = rt.focus.focusedPane()
    ck has and now != paneEditor
    let after = screen.stripSpans(paneEditor)
    checkpoint("editor strip after F6 " & $after)
    ck after.countRole(srTabActive) == 1
    ck after.countRole(srTabActiveFocused) == 0
    # The editor's strip ground is what it was while it had the focus.
    ck after.countRole(srTabBar) == editor.countRole(srTabBar)
    let moved = screen.stripSpans(now)
    checkpoint($now & " strip " & $moved)
    ck moved.countRole(srTabActiveFocused) == 1

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
