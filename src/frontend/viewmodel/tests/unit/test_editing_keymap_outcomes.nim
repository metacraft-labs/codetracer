## test_editing_keymap_outcomes.nim — what the editing layer
## (`editing_keymap`) tells its caller about a key, at the edges its header
## promises:
##
##   * a key that completes no open prefix ABANDONS it, and says so — not
##     "unbound", which a status line words differently;
##   * `applyKey`'s `KeyStep` carries the timeout, so a front-end that only
##     sees the step can say a prefix expired;
##   * `reachableOperations` is ascending and distinct, the set `DIFF-4`
##     compares.
##
## No mocks: the Vim base the product ships, a document, the one resolver.

import std/[algorithm, sets, unittest]
import ../../../../common/assertion_tally

import ../../editor/[editor_state, wrap]
import ../../keymap/[base_keymaps, editing_keymap]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 9

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Doc = "alpha beta\n"
  UnboundKey = "Shift+F7"
    ## A key the Vim base binds in no editing mode, so it completes nothing.

let
  vim = keymapOf(bkVim)
  normal = EditingScope(model: bkVim, product: pmEdit, pane: epEditor,
                        mode: emNormal, textEntry: false)

proc withPrefixG(): EditorState =
  ## A document whose user has typed `g` at time 0 — Vim's prefix of `gg`.
  result = initEditorState(Doc)
  result.pending = PendingChords(chords: @["g"], startedMs: 0)

suite "a key that ends nothing says why":

  test "a key that completes no open prefix abandons it":
    let r = resolveKey(withPrefixG(), vim.keymap, normal, UnboundKey, 0)
    ck r.kind == erNothing
    ck r.reason == nrPrefixAbandoned
    ck r.pending.chords.len == 0 and not r.timedOut

suite "one applied key, as a value":

  test "the step says the prefix timed out":
    let late = pendingTimeoutOf(bkVim) + 1
    let step = applyKey(withPrefixG(), vim.keymap, normal, UnboundKey,
                        WrapSettings(), late)
    ck step.kind == erNothing
    ck step.timedOut
    let inTime = applyKey(withPrefixG(), vim.keymap, normal, UnboundKey,
                          WrapSettings(), 0)
    ck not inTime.timedOut

suite "what a base reaches":

  test "the reachable operations are ascending and distinct":
    let ops = reachableOperations(vim.keymap, bkVim)
    ck ops.len > LayerReachedOperations.len
    ck ops == sorted(ops)
    ck ops.toHashSet.len == ops.len

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
