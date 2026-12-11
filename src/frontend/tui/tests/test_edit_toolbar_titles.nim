## test_edit_toolbar_titles.nim — Tier 1: what Edit mode's toolbar buttons
## SAY, and whether a button the shared model turned off stays off.
##
## ## What this suite asserts, and which promises
##
## `host/edit_toolbar_host.nim` turns the shared Edit-mode toolbar model's
## buttons (`viewmodel/viewmodels/edit_mode_toolbar.editModeToolbar`) into the
## top bar's `EditCommandView`s. Two doc comments state what that composition
## must keep:
##
##   * `edit_toolbar_host.commandView`: *"Its title follows the desktop
##     view's `buttonTitle`: why it is off, else its tooltip, else the command
##     line it runs."*
##   * `app/views/top_bar.EditCommandView.title`: *"What it does or why it is
##     off (`buttonTitle`'s rule): its tooltip, and what a press on a disabled
##     one says."* — and the runtime's `pressEditCommand`: *"A disabled button
##     says why it is off."*
##
## So three things are asserted, each on the composed value and again through
## the runtime the binary runs (the composer installed as `main.nim`'s Edit
## loop installs it):
##
##   1. a DISABLED button's title is the reason it is off;
##   2. an ENABLED button's title is its tooltip, which takes precedence over
##      its command line — while the command line stays exactly what a press
##      runs;
##   3. a button the shared model disables is composed DISABLED: drawn muted
##      (`top_bar` paints an off button in `srChromeMuted`), and a press on it
##      says why and asks the host for nothing.
##
## ## Where the expected strings come from
##
## From the shared model's documented answers for two project listings,
## written here as LITERALS rather than read back from the model:
##
##   * a Cargo project (`Cargo.toml`): Build is the conventional `cargo build`
##     (`edit_mode_toolbar.buildProposal`), enabled on the desktop profile,
##     and its tooltip is the command line followed by ` — inferred from
##     <marker>` (`conventionalTooltip`); Run is disabled, because
##     `runProposal` has a recorder command only for Noir and answers every
##     other kind with its reason;
##   * a JavaScript project (`package.json` and no build script): Build is
##     disabled too, for `buildProposal`'s package.json reason.
##
## A check that compared a title with the same model's `reason` or `tooltip`
## field would agree with a host that read the wrong field consistently, which
## is exactly the defect class here; a literal does not.
##
## ## The one stand-in, and why it is not a mock
##
## `EditServices.startTask` is a CAPTURING SEAM: the closure records the
## command line, folder and task name a Build press hands the host and answers
## that it started — the seam `test_editor_caret_and_edit_toolbar.nim` uses.
## Nothing asserted is invented by it; running cargo would test cargo.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test`
## template injects into its own scope; inside a `proc` that symbol is
## invisible and a failed check still prints `[OK]`. The helpers below return
## values and call `check` nowhere.

import std/[strutils, unittest]
import ../../../common/assertion_tally

import codetracer_embed

import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell
import ../app/views/styled_row
import ../app/views/top_bar
import ../host/edit_toolbar_host

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 29

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 40
  Project = "demo"
  MainFile = "src/main.rs"
  MainText = "fn main() {\n    println!(\"hi\");\n}\n"

  CargoListing = @["Cargo.toml", MainFile]
  CargoBuildLine = "cargo build"
    ## What Build runs for a `Cargo.toml` (`buildProposal`'s Cargo row).
  CargoBuildTooltip = "cargo build — inferred from Cargo.toml"
    ## The conventional command's tooltip: the line, then the marker that
    ## selected it.
  CargoRunReason = "Run records a trace, and recording Rust (Cargo) needs " &
    "an entry point that no marker file names. Declare a configuration in " &
    "`.vscode/launch.json` and it appears here."
    ## Why Run is off for a Cargo project (`runProposal`).

  JsListing = @["package.json", "index.js"]
  JsBuildReason = "this project's package.json declares no build script, " &
    "and there is no npm command that is right for every project without " &
    "one. Add scripts.build and the Build button turns on."
  JsRunReason = "Run records a trace, and recording JavaScript / " &
    "TypeScript needs an entry point that no marker file names. Declare a " &
    "configuration in `.vscode/launch.json` and it appears here."

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc editingRuntime(listing: seq[string]): TuiRuntime =
  ## A runtime in EDIT mode with `src/main.rs` open and focused, the Files
  ## pane listing `listing`, and the host's toolbar composer installed — as
  ## `main.editInteractive` installs it.
  let app = newTuiApp()
  app.projectRoot = Project
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  app.editToolbarComposer = composeEditCommands
  discard app.editSession.openFile(MainFile, MainText)
  app.fileTree.files = listing
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.focus.focusPaneKind(paneEditor)

proc viewOf(views: seq[EditCommandView]; id: string): EditCommandView =
  ## The button with `id`, or an empty view — whose every field then fails
  ## the assertions below by name instead of raising out of the case.
  for v in views:
    if v.id == id:
      return v
  EditCommandView()

proc segmentCol(screen: ShellScreen; index: int): int =
  ## The first cell of the `index`th Edit command's segment on row 0, -1 when
  ## it is not drawn.
  result = -1
  for s in screen.topBarLayout.segments:
    if s.part == tpEditCommand and s.index == index:
      return s.col

proc roleAt(screen: ShellScreen; row, col: int): SemanticRole =
  ## The style role of one cell, walking the row's spans by their CELL width
  ## (a wide glyph earlier on the row must not shift the column).
  var at = 0
  for span in screen.styledRows[row]:
    let w = cellWidthOf(span.text)
    if col >= at and col < at + w:
      return span.style.role
    at += w
  srNone

proc sgr(col: int; pressed: bool): string =
  ## A left-button SGR-1006 report on row 0 at the 0-based `col`.
  "\x1b[<0;" & $(col + 1) & ";1" & (if pressed: "M" else: "m")

suite "Edit mode's toolbar: titles and the disabled state":

  test "a Cargo project: Build is titled by its tooltip, Run is off and titled by why":
    # THE TWO RULES ON ONE BAR. Build has a tooltip AND a command line, so a
    # host that put the command line first would title it `cargo build`; Run
    # is off with a reason and has neither, so a host that consulted the
    # reason only for an ENABLED button would title it `Run`.
    let views = composeEditCommands(CargoListing)
    checkpoint($views)
    ck views.len == 2
    let build = views.viewOf("build-image")
    let run = views.viewOf("run-image")
    # Rule 2: the tooltip, in preference to the command line…
    ck build.enabled
    ck build.label == "Build"
    ck build.title == CargoBuildTooltip
    # …which is still exactly what a press runs, so the two really differ
    # here and the precedence is observable.
    ck build.commandLine == CargoBuildLine
    ck build.title != build.commandLine
    # Rules 1 and 3: Run is composed OFF, and its title is why.
    ck not run.enabled
    ck run.label == "Run"
    ck run.title == CargoRunReason
    ck run.commandLine == ""

  test "a project whose Build is off too: every disabled button says why":
    # The same rule for the OTHER button, so it is not a property of Run's id
    # or of its position: a `package.json` with no build script leaves both
    # buttons off, each with its own reason, and neither has a tooltip or a
    # command line to fall back to.
    let views = composeEditCommands(JsListing)
    checkpoint($views)
    ck views.len == 2
    let build = views.viewOf("build-image")
    let run = views.viewOf("run-image")
    ck not build.enabled
    ck build.title == JsBuildReason
    ck build.commandLine == ""
    ck not run.enabled
    ck run.title == JsRunReason
    ck run.commandLine == ""

  test "through the runtime: Run is drawn muted, a press on it says why and starts nothing":
    let rt = editingRuntime(CargoListing)
    var started: seq[(string, string, string)] = @[]
    rt.editServices.startTask = proc(command, dir, task,
                                     matcher: string): BuildStartResult =
      started.add (command, dir, task)
      BuildStartResult(ok: true)
    rt.editServices.projectDir = proc(): string = Project
    let screen = rt.shellScreenOf()
    checkpoint(screen.rows[0])
    # The bar the runtime draws carries the composed titles.
    let bar = screen.topBar.editCommands
    ck bar.len == 2
    ck bar.viewOf("build-image").title == CargoBuildTooltip
    ck bar.viewOf("run-image").title == CargoRunReason
    # DRAWN: Build (index 0) in the chrome's text role, Run (index 1) muted.
    let buildCol = screen.segmentCol(0)
    let runCol = screen.segmentCol(1)
    ck buildCol >= 0
    ck runCol > buildCol
    ck screen.roleAt(0, buildCol + 1) == srChromeText
    ck screen.roleAt(0, runCol + 1) == srChromeMuted

    # A PRESS ON THE DISABLED RUN: the status line says why it is off, and
    # nothing is asked of the host — no recording requested, no task started.
    rt.app.notification = ""
    let pressed = rt.handleToken(sgr(runCol + 1, pressed = true), 0)
    discard rt.handleToken(sgr(runCol + 1, pressed = false), 0)
    checkpoint("after the Run press: " & rt.app.notification)
    ck pressed.paneClick.kind == pcNone
    ck started.len == 0
    ck rt.app.notification.startsWith("Run")
    ck rt.app.notification.endsWith(CargoRunReason)

    # THE POSITIVE TWIN, through the same press path: the enabled Build
    # starts its command line — not its title — in the project folder.
    discard rt.handleToken(sgr(buildCol + 1, pressed = true), 1)
    discard rt.handleToken(sgr(buildCol + 1, pressed = false), 1)
    ck started == @[(CargoBuildLine, Project, "Build")]

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
