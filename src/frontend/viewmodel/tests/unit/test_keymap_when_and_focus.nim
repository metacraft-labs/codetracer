## test_keymap_when_and_focus.nim — a binding's `when` condition
## (`when_expr`), the context keys it reads (`context_keys`) and the tables a
## focused element contributes (`scope_path`), at the edges their headers
## promise:
##
##   * `parseWhen` reads a quoted value whole, and refuses trailing text
##     with the reason;
##   * `$` prints an `||` inside an `&&` with its parentheses, so the printed
##     condition means what was written;
##   * `editorContextKeys` reports a document's pending chord;
##   * a list pane's own table comes before the shared list table, so a row
##     of the pane takes a chord from a row of every list.
##
## No mocks: the parser, the one context-key function, the scope helpers and
## the router a front-end routes through.

import std/unittest
import ../../../../common/assertion_tally

import ../../editor/editor_state
import ../../keymap/[context_keys, editing_keymap, keymap_router, scope_path,
                     user_keymap, when_expr]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 8

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                        keyProtocol: kpNative)
  Debugging = SessionFacts(product: pmDebug, replayLoaded: true)
  Free = "ctrl+alt+shift+f8"
    ## A chord no base binds, so the rows planted on it meet only each other.

proc parsed(text: string): WhenExpr =
  let p = parseWhen(text)
  doAssert p.ok, text & ": " & p.message
  p.expr

suite "a condition, read and printed":

  test "a quoted value is read whole":
    let p = parseWhen("paneKind == 'calltrace'")
    ck p.ok and $p.expr == "paneKind == calltrace"

  test "trailing text is refused, and named":
    let p = parseWhen("editorFocus )")
    ck not p.ok and p.message == "unexpected ')'"

  test "an || inside an && keeps its parentheses":
    let text = "(editorFocus || listFocus) && replayLoaded"
    ck $parsed(text) == text

suite "the context keys of a document":

  test "a pending chord is reported":
    var st = initEditorState("abc")
    ck editorContextKeys(st, pmEdit, Desktop).values[ckChordPending] ==
       "false"
    st.pending.chords = @["g"]
    ck editorContextKeys(st, pmEdit, Desktop).values[ckChordPending] ==
       "true"

suite "the tables of a focused list pane":

  test "its own table comes before the shared list table":
    ck tablesOf(pane("calltrace")) == @[PaneTablePrefix & "calltrace",
                                        ListTable]

  test "so its row takes a chord from a row of every list":
    var r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(
      "[{\"key\": \"" & Free & "\", \"command\": \"list.activate\"}," &
      " {\"key\": \"" & Free & "\", \"command\": \"calltrace.toggle-call\"}]"))
    ck r.errors.len == 0
    let res = r.route(Debugging, @[element(ekWindow, "window"),
                                   pane("calltrace")], nmNormal,
                      normalizeChordSequence(Free), 1_000)
    ck res.kind == erOperation and res.operation == "calltrace.toggle-call"

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
