## test_context_menu_hint.nim — the one non-interactive row in the context
## menus (`views/context_menu_hint`): the line that names the browser's own
## way back to its native menu.
##
##   * in a browser the row is there, and says the one gesture every engine
##     measured honours (Shift + right-click), naming no browser;
##   * in Electron there is no row: nothing draws a native menu over ours,
##     so the gesture would do nothing there and the hint would be false;
##   * the row is no command: its class is not a command's (`context-menu-
##     item`, `ct-menu-item`), so it is never highlighted, pointed at or
##     traversed as one, and its id is the stable one the GUI suite finds.
##
## No mocks: pure values. Runs on the C, JS and WebAssembly backends.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../views/context_menu_hint

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 8

suite "the browser-menu hint row":

  test "in a browser: the row, naming the gesture and no browser":
    let text = contextMenuBrowserHint(inElectron = false)
    ck text == ContextMenuBrowserHintText
    ck "Shift + right-click" in text
    for browser in ["Chrome", "Firefox", "Safari"]:
      ck browser notin text

  test "in Electron: no row":
    ck contextMenuBrowserHint(inElectron = true) == ""

  test "the row is no command: its class and id are its own":
    ck ContextMenuHintClass notin ["context-menu-item", "ct-menu-item"]
    ck ContextMenuHintId == "context-menu-browser-hint"

whenEveryTestRan "the suite ran every assertion":
  check CHECKS == ExpectedAssertions
