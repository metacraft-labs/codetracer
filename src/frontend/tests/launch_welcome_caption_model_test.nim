## launch_welcome_caption_model_test.nim
##
## THE WELCOME SCREEN CODETRACER LAUNCHES INTO HAS A CAPTION BAR TO DRAW
## (issue #884).
##
## ## The defect this pins
##
## `ui_js.onWelcomeScreen` (`CODETRACER::welcome-screen`, sent by
## `index/startup.nim` when nothing is to be opened) is the only route into a
## welcome screen that neither `createUIComponents` (`onInit`, `onNoTrace`)
## nor the "+" tab's `session_switch.createNewSession` runs before. Its first
## `tryInitLayout` renders the menu shell once, and only
## `if not data.ui.menu.isNil`; the shell then shows the navigation menu (the
## logo and its folders) only for a non-nil `data.ui.menuNode`
## (`menu.buildMenuShellModel`, `showNavigation`). Before codetracer 73c7a1b09
## the launch made neither, so the launch screen drew no window buttons on
## Linux and Windows; 73c7a1b09 made the menu component and still left
## `menuNode` nil, so it drew the window buttons and no navigation menu.
##
## The handler now builds both through `session_switch.ensureLaunchCaptionModel`
## before its first layout. What runs that call, and in what order, is held by
## the source contract in
## `src/tests/gui/tests/session-chrome/new_trace_caption_chrome_test.nim`
## ("the launch welcome screen builds its caption model before its first
## layout"), because `ui_js` is the renderer's entry module and cannot be
## imported by a suite.
##
## ## What is asserted
##
## On the window `Data` `types` builds at load (no menu component, no menu
## model, as at launch), `ensureLaunchCaptionModel`:
##
##   * makes the menu component and installs the program menu as
##     `data.ui.menuNode`;
##   * gives a menu shell model with `showNavigation` and `showWindowMenu`
##     on a platform that draws both itself (the desktop profile without a
##     native menu bar: Linux and Windows), and with the program menu's
##     folders as its root nodes;
##   * on a second call keeps the menu component it made (the guard), and
##     takes the new program menu.
##
## ## What is real, and the stand-ins
##
## REAL: `types`' window `Data` and its first session;
## `utils.makeMenuComponent` (through the helper);
## `session_switch.ensureLaunchCaptionModel`; `menu.buildMenuShellModel`;
## `platform_host.ctTopbar` reading the installed platform.
##
## THE STAND-INS, and why:
##
##   * The program menu is a two-folder `MenuNode` built here, in place of
##     `ui_js.webTechMenu(data, "CodeTracer")`: `webTechMenu` is private to
##     `ui_js`, which is the renderer's entry module. The helper takes the
##     node it installs, so what is under test — that the launch's caption
##     model is complete — does not depend on which menu it is handed.
##   * The platform is `newPlatform(desktopProfile)`, installed explicitly,
##     so the topbar is Linux's (in-page menu, window buttons) whichever host
##     runs the suite, rather than whatever `ctPlatform()` would bootstrap.
##
## Lane: `renderer-dom`, compiled as the renderer is (`nim js -d:ctRenderer`,
## browser target) and run by `jsdom-run.mjs`. Without `-d:nodejs`
## `std/unittest` cannot set the exit status, so this suite sets it and
## prints `[OK]` / `[FAILED]` lines for the lane runner to count.

import ./legacy_loop_dom_bootstrap
# `buildMenuShellModel` builds the menu's search index with the shipped
# fuzzysort, which the page loads as a global, and reads `screen`, which
# jsdom puts on its window only (`isWindowMaximizedForMenu`). Both as
# `menu_chord_lookups_dom_test.nim` provides them: the real library and
# jsdom's own `window.screen`.
{.emit: "if (typeof globalThis.screen === 'undefined') globalThis.screen = window.screen;".}
{.emit: "globalThis.fuzzysort = require(globalThis.ctRepoRoot + '/node_modules/fuzzysort/fuzzysort.js');".}
import std/[unittest, jsffi]

import ../types
# `session_switch` compiles only when entered where the renderer enters it:
# at `renderer`, then `ui/layout` (see `debug_toolbar_follows_active_tab_test`).
import ../renderer
import ../ui/layout
import ../ui/session_switch
import ../ui/menu
import ../platform_host
import ../viewmodel/platform/platform
import ../viewmodel/platform/capabilities
import ../viewmodel/viewmodels/topbar_actions

const ExpectedChecks = 13
var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
  check cond

template scenario(name: string; body: untyped) =
  ## One named case: `[OK]` when none of its checks failed.
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

proc programMenu(title: cstring): MenuNode =
  ## A program menu with two folders, each with one item, shaped as
  ## `webTechMenu`'s root is: a folder whose elements are the menu bar's.
  proc folder(name: cstring; item: cstring; action: ClientAction): MenuNode =
    MenuNode(kind: MenuFolder, name: name, enabled: true, role: cstring"",
             elements: @[MenuNode(kind: MenuElement, name: item,
                                  action: action, enabled: true,
                                  elements: @[], role: cstring"")])
  MenuNode(kind: MenuFolder, name: title, enabled: true, role: cstring"",
           elements: @[folder(cstring"File", cstring"Open", openFile),
                       folder(cstring"View", cstring"Command Search",
                              commandSearch)])

# Linux's caption bar: the menu drawn in the page and the window buttons.
installPlatform(newPlatform(desktopProfile))


scenario "the platform under test draws the in-page menu and the window buttons":
  # The control: without it a profile that drew neither would let the
  # shell-model checks below pass for the wrong reason, or fail for one.
  ck ctTopbar().has(tbaInPageMenu)
  ck ctTopbar().has(tbaWindowControls)

scenario "the launch starts with no caption model":
  # The state `onWelcomeScreen` is entered in: nothing has made a menu
  # component or a program menu for this window yet.
  ck data.ui.menu.isNil
  ck data.ui.menuNode.isNil

let launchMenu = programMenu(cstring"CodeTracer")
data.ensureLaunchCaptionModel(launchMenu)

scenario "the launch caption model has a menu component and the program menu":
  ck not data.ui.menu.isNil
  ck not data.ui.menuNode.isNil
  ck data.ui.menuNode == launchMenu

scenario "the launch caption model shows the navigation menu and the window buttons":
  if data.ui.menu.isNil:
    # A nil component cannot build a model; the case above already failed
    # by name, and this one fails too rather than skipping.
    for _ in 0 ..< 4: ck false
  else:
    let model = data.ui.menu.buildMenuShellModel()
    ck model.showNavigation
    ck model.showWindowMenu
    ck model.rootNodes.len == 2
    ck model.rootNodes.len == 2 and model.rootNodes[0].name == "File"

scenario "a second launch keeps the menu component and takes the new program menu":
  let component = data.ui.menu
  let secondMenu = programMenu(cstring"CodeTracer")
  data.ensureLaunchCaptionModel(secondMenu)
  ck not component.isNil and data.ui.menu == component
  ck data.ui.menuNode == secondMenu

# Every check above ran: a scenario that stopped early is a failure, not a
# shorter pass.
if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
