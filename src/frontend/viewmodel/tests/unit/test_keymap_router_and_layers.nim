## test_keymap_router_and_layers.nim — the router's state (`keymap_router`)
## and its stack of pushed layers (`layer_stack`), at the edges their headers
## promise:
##
##   * an owner's unmount pops exactly that owner's layers and answers them
##     NEWEST FIRST, so each mode is told in the reverse of the order it was
##     entered; every other layer keeps its place;
##   * the active layers are answered newest first — the order resolution
##     consults them in — and the status line names the newest;
##   * `indexOfLayer` finds a layer by its table AND its owner, so a mode
##     never finds another owner's layer of its table, nor its own layer of
##     another table;
##   * a base with no pending timeout (CUA, like VS Code on `Ctrl+K`) waits
##     for the next key: its pending prefix has no deadline and the clock
##     never expires it; a new base drops a half-typed prefix, which belonged
##     to the old base's grammar;
##   * a user row shadows what it takes a chord from — a base row, or an
##     EARLIER row of the file — and never itself;
##   * what the user is shown: an inert-key note only for a key inert in
##     this product mode, a shortcut reference with one heading per layer,
##     and a load summary that names the first row that did not load.
##
## No mocks: the router and the stack as values.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../keymap/[context_keys, editing_keymap, keymap_router,
                     layer_stack, scope_path]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 24

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "the stack of pushed layers":

  test "an owner's unmount answers its layers newest first":
    let (s1, t1) = initLayerStack().push("find", "calltrace", "FIND")
    let (s2, t2) = s1.push("palette", "calltrace", "PALETTE")
    let (s3, t3) = s2.push("context-menu", "editor", "MENU")
    let (rest, popped) = s3.unmount("calltrace")
    ck popped.len == 2 and popped[0].token == t2 and popped[1].token == t1
    ck rest.layers.len == 1 and rest.layers[0].token == t3

  test "the active layers are newest first, and the newest names the mode":
    let (s1, t1) = initLayerStack().push("find", "calltrace", "FIND")
    let (s2, t2) = s1.push("palette", "window", "PALETTE")
    let path = @[element(ekWindow, "window"), pane("calltrace")]
    let active = s2.activeLayers(path)
    ck active.len == 2 and active[0].token == t2 and active[1].token == t1
    ck s2.topLabel(path) == "PALETTE"

  test "a layer is found by its table and its owner together":
    let (s1, _) = initLayerStack().push("find", "calltrace", "FIND")
    let (s2, _) = s1.push("palette", "editor", "PALETTE")
    ck s2.indexOfLayer("find", "calltrace") == 0
    ck s2.indexOfLayer("palette", "editor") == 1
    ck s2.indexOfLayer("find", "editor") == -1
    ck s2.indexOfLayer("palette", "calltrace") == -1

const
  Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                        keyProtocol: kpNative)
  Editing = SessionFacts(product: pmEdit,
                         editor: EditorFacts(readOnly: false, mode: emInsert))

suite "the pending prefix":

  test "CUA waits on Ctrl+K for the next key: no deadline, nothing expires":
    var r = initKeymapRouter(bkCua, Desktop)
    ck r.route(Editing, EditorScopePath, nmNormal, "Ctrl+k", 1_000).kind ==
       erPending
    ck r.pendingDueMs == -1
    ck not r.expirePending(1_000_000)
    ck r.pending.chords == @["Ctrl+k"]

  test "a new base drops a half-typed prefix":
    var r = initKeymapRouter(bkCua, Desktop)
    discard r.route(Editing, EditorScopePath, nmNormal, "Ctrl+k", 1_000)
    r.switchBase(bkEmacs, ksCommand)
    ck r.pending.chords.len == 0
    ck r.pendingLabel == ""

const Unbound = "ctrl+alt+shift+f9"
  ## A chord no base binds, so a user row on it meets only the user's rows.

suite "the user's rows over the base":

  test "a row on a chord nothing else binds shadows nothing":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(
      "[{\"key\": \"" & Unbound & "\", \"command\": \"debugger.step-over\"}]"))
    ck r.errors.len == 0 and r.user.bindings.len == 1
    ck r.shadows.len == 0

  test "a later row on the same chord shadows the earlier one, once":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(
      "[{\"key\": \"" & Unbound & "\", \"command\": \"debugger.step-over\"}," &
      " {\"key\": \"" & Unbound & "\", \"command\": \"debugger.continue\"}]"))
    ck r.shadows.len == 1
    ck r.shadows[0].userIndex == 1 and r.shadows[0].shadowedIndex == 0

suite "what the user is shown":

  test "only a key inert in this product mode has an inert note":
    let r = initKeymapRouter(bkCua, Desktop)
    ck r.inertNote(EditingResolution(kind: erNothing, reason: nrUnbound),
                   Editing, EditorScopePath, nmNormal) == ""
    ck r.inertNote(EditingResolution(kind: erNothing, reason: nrDisabled,
                                     operation: "debugger.step-over"),
                   Editing, EditorScopePath, nmNormal).len > 0

  test "the shortcut reference has one heading per layer":
    let lines = referenceLines(@[
      ReferenceEntry(layer: "user:global", keyText: "F6",
                     operation: "debugger.step-over"),
      ReferenceEntry(layer: "base:global", keyText: "F10",
                     operation: "debugger.step-over")])
    ck lines.len == 4
    ck lines[0] == "[user:global]" and lines[2] == "[base:global]"

  test "the load summary names the first row that did not load":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(
      "[{\"key\": \"f6\", \"command\": \"nosuch.operation\"}]"))
    ck r.errors.len == 1
    ck r.loadSummary.endsWith("; 1 not loaded, first: " &
                              describe(r.errors[0]))

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
