## The Event Log's Messages rows draw the 1:N counterpart picker.
##
## Spec: Correlation-Markers §5.1 (the boundary chip, "[order-processing]")
## and §5.3 (a chip whose message has several counterparts, a multicast,
## opens a menu of the peers; a 1:1 chip jumps straight to its one
## counterpart).
##
## The regression: since the Messages section took over the marker rows
## (c8ba7fe86, 2026-12-15), a row's chip still called
## `EventLogVM.jumpToCounterpartOf`, which for a multicast opens
## `vm.counterpartPicker`, but no view drew the picker: the click visibly did
## nothing. The marker rows it replaced (`renderMarkerRow`) drew the menu
## under the chip, and printed the chip as "[<boundary>]"; the Messages rows
## printed the bare boundary.
##
## Drawn here by `renderEventLogPanel` under isonim's `MockRenderer`, over a
## real `EventLogVM` and store, as `test_shared_rows_are_controls.nim` draws
## the panel. That renderer rather than a jsdom `WebRenderer` test
## (`src/frontend/tests/row_links_dom_test.nim`): the panel is generic over
## the renderer, the chip and the options are plain `onclick` listeners a
## `fireEvent("click")` runs, and this directory's lanes (`vm-unit`, and
## `vm-unit-js` on node) pick the file up by its name with no runner, page or
## DOM shim of its own. The backend is a `MockBackendService`; what a jump
## did is read as the ViewModel test reads it
## (`test_event_log_marker_vm.nim`, "1-to-many multicast counterpart
## picker"): the process switch it asked for and the `ct/goto-ticks` it sent.
##
## RED WITHOUT THE FIX, read off the tree before it (nothing is compiled
## where this was written): `renderEventLogMessagesRows` drew the row as
## arrow, `span.marker-boundary-chip` (text `item().boundaryId`), value and
## source, with no `marker-boundary-chip-wrapper`, no `aria-expanded` and no
## `marker-counterpart-menu` anywhere in it, and nothing else in the panel
## drew one (`renderMarkerRow`, which did, had no caller; it is gone with the
## fix, whose menu is its markup). So after the chip's
## click opens the picker, step (c)'s `menus.len == 1` and
## `options.len == 3` fail, as does (b)'s chip text "[block-gossip]" (it was
## "block-gossip"); (d) has no option to press, so the jump to `rec-prysm`
## never happens.
##
## THE DIRECTION SLOT (second test). D-60 (docs/UI-Design-Decisions.md):
## sent and received are icons the stylesheet paints, and an unknown
## direction keeps its "?"; the marker rows also printed a milestone's "◆"
## (`directionDisplayIcon`). RED WITHOUT THE FIX: the Messages row's
## `span.event-log-message-arrow` had a `discard` body, so it held no text
## for any direction, and no stylesheet rule paints the milestone or
## unknown slot (`event_log_messages.styl` masks only `-send` / `-recv`);
## the slot was empty, and the milestone's "◆" and the unknown's "?"
## comparisons fail. Its name was "Unknown", not the marker rows' "Unknown
## direction". The sent row's empty slot is the control: it passes on both
## trees.
##
## Compile + run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_event_log_messages_counterpart_picker.nim

import std/[json, options, strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/core/[async_compat, owner, signals]
import isonim/testing/mock_dom

import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/event_log_vm
import ../../views/isonim_event_log_view

# Counted, so a run that skipped a guarded block cannot pass by asserting
# nothing.
const ExpectedAssertions = 64

var checks = 0
template ck(cond: untyped) =
  inc checks
  check cond

proc hasClass(node: MockNode; cls: string): bool =
  node.kind == mnkElement and
    cls in node.attributes.getOrDefault("class", "").split(' ')

proc allByClass(node: MockNode; cls: string; found: var seq[MockNode]) =
  if node.isNil: return
  if node.hasClass(cls):
    found.add node
  for child in node.children:
    allByClass(child, cls, found)

proc allByClass(node: MockNode; cls: string): seq[MockNode] =
  allByClass(node, cls, result)

proc firstByClass(node: MockNode; cls: string): MockNode =
  let found = node.allByClass(cls)
  if found.len > 0: found[0] else: nil

proc childrenByClass(node: MockNode; cls: string): seq[MockNode] =
  ## The DIRECT element children carrying `cls`.
  if node.isNil: return
  for child in node.children:
    if child.hasClass(cls):
      result.add child

proc attr(node: MockNode; name: string): string =
  if node.isNil: "<no element>" else: node.attributes.getOrDefault(name, "<unset>")

proc styleOf(node: MockNode; prop: string): string =
  if node.isNil: "<no element>" else: node.styles.getOrDefault(prop, "<unset>")

proc textOf(node: MockNode): string =
  if node.isNil: "<no element>" else: node.textContent

proc rowFor(panel: MockNode; boundaryId: string): MockNode =
  ## The Messages row of `boundaryId`, looked up afresh: the rows' list is
  ## reactive, so a node held across a change may be one it replaced.
  for row in panel.allByClass("marker-row"):
    if row.attr("data-boundary-id") == boundaryId:
      return row

proc multicastRow(): MarkerEventRow =
  ## The ViewModel test's sender: one block gossiped to three peers.
  MarkerEventRow(
    eventIndex: 0,
    markerId: 7,
    boundaryId: "block-gossip",
    direction: mdSend,
    keyText: "block_root",
    keyValue: "0x9a4f3b8c",
    showValue: "slot=42",
    sourcePath: "nimbus/beacon_node.nim",
    sourceLine: 42,
    stepId: 100,
  )

proc unicastRow(): MarkerEventRow =
  ## A 1:1 pair: one request, one receiver.
  MarkerEventRow(
    eventIndex: 1,
    markerId: 8,
    boundaryId: "order-processing",
    direction: mdSend,
    keyText: "msg.id",
    keyValue: "K1",
    showValue: "outbound",
    sourcePath: "src/sender.py",
    sourceLine: 7,
    stepId: 10,
  )

const ThreePeers = """
{
  "counterparts": [
    {"recordingId": "rec-lighthouse", "role": "lighthouse-cl", "stepId": 210,
     "sourcePath": "lighthouse/gossip.rs", "sourceLine": 88, "markerId": 1,
     "boundaryId": "block-gossip", "direction": "recv",
     "keyText": "block_root", "keyValue": "0x9a4f3b8c"},
    {"recordingId": "rec-prysm", "role": "prysm-cl", "stepId": 225,
     "sourcePath": "prysm/sync/sub_block.go", "sourceLine": 115, "markerId": 2,
     "boundaryId": "block-gossip", "direction": "recv",
     "keyText": "block_root", "keyValue": "0x9a4f3b8c"},
    {"recordingId": "rec-lodestar", "role": "lodestar-cl", "stepId": 240,
     "sourcePath": "lodestar/gossip.ts", "sourceLine": 64, "markerId": 3,
     "boundaryId": "block-gossip", "direction": "recv",
     "keyText": "block_root", "keyValue": "0x9a4f3b8c"}
  ]
}
"""

const OnePeer = """
{
  "counterparts": [
    {"recordingId": "rec-receiver", "role": "receiver", "stepId": 30,
     "sourcePath": "src/receiver.py", "sourceLine": 12, "markerId": 9,
     "boundaryId": "order-processing", "direction": "recv",
     "keyText": "msg.id", "keyValue": "K1"}
  ]
}
"""

suite "the Event Log's Messages rows draw the 1:N counterpart picker":

  test "a multicast chip opens its peers' menu, a peer's press jumps there; a 1:1 chip opens none":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createEventLogVM(store)
      drainPlatformCallbacks()
      var switchedTo = ""
      vm.onSwitchProcessProc = proc(recordingId: string) =
        switchedTo = recordingId

      let multicast = multicastRow()
      vm.markerRows.val = @[multicast, unicastRow()]
      # Matched in order, one per lookup: the multicast chip is pressed first
      # (its second press is answered from the counterpart cache), the 1:1
      # chip last.
      mock.expect("ct/pairIndexLookup", parseJson(ThreePeers))
      mock.expect("ct/pairIndexLookup", parseJson(OnePeer))

      let panel = renderEventLogPanel[MockRenderer, MockNode](
        MockRenderer(), vm, messagesOpen = false)
      drainPlatformCallbacks()

      # (a) The Messages fold opens, so its rows show.
      let section = panel.firstByClass("event-log-messages")
      ck section.attr("style") == "display: none"
      let toggle = panel.firstByClass("event-log-messages-toggle")
      ck not toggle.isNil
      if not toggle.isNil:
        toggle.fireEvent("click")
      drainPlatformCallbacks()
      ck section.attr("style") == "display: "

      # (b) VACUITY GUARD: the multicast's row and its chip are there, and
      # the chip says "[<boundary>]" (§5.1). Closed, no peer is listed.
      var row = panel.rowFor("block-gossip")
      ck not row.isNil
      var chip = row.firstByClass("marker-boundary-chip")
      ck not chip.isNil
      ck chip.textOf == "[block-gossip]"
      ck chip.attr("title") == "Go to the other side of this message"
      ck chip.attr("aria-haspopup") == "menu"
      ck chip.attr("aria-expanded") == "false"
      ck row.allByClass("marker-counterpart-option").len == 0

      # (c) The chip's press (`vm.jumpToCounterpartOf(item())`, the path the
      # ViewModel test takes) resolves three peers and opens the picker;
      # the row now draws it under the chip. RED WITHOUT THE FIX: the row has
      # no `marker-counterpart-menu` at all (see the header).
      mock.clearReceivedCommands()
      if not chip.isNil:
        chip.fireEvent("click")
      drainPlatformCallbacks()
      ck vm.isCounterpartPickerOpenFor(multicast)
      ck vm.counterpartPicker.val.counterparts.len == 3
      row = panel.rowFor("block-gossip")
      chip = row.firstByClass("marker-boundary-chip")
      ck chip.attr("aria-expanded") == "true"
      let wrapper = row.firstByClass("marker-boundary-chip-wrapper")
      ck not wrapper.isNil
      let menus = row.allByClass("marker-counterpart-menu")
      ck menus.len == 1
      let menu = if menus.len == 1: menus[0] else: nil
      ck not chip.isNil and not wrapper.isNil and chip.parent == wrapper
      ck not menu.isNil and not wrapper.isNil and menu.parent == wrapper
      ck menu.attr("role") == "menu"
      ck menu.styleOf("display") == "block"
      let options = menu.childrenByClass("marker-counterpart-option")
      ck options.len == 3
      let peers = vm.counterpartPicker.val.counterparts
      var labels: seq[string] = @[]
      if options.len == 3 and peers.len == 3:
        for i in 0 ..< 3:
          labels.add options[i].firstByClass("marker-counterpart-peer").textOf
          ck labels[i] == counterpartDisplayLabel(peers[i])
          ck options[i].firstByClass("marker-counterpart-meta").textOf ==
            counterpartDisplayMeta(peers[i])
          ck options[i].attr("role") == "menuitem"
          ck options[i].attr("data-recording-id") == peers[i].recordingId
      # The labels themselves, so a label proc that answered "" for every
      # peer could not pass the comparison above.
      ck labels == @["lighthouse-cl", "prysm-cl", "lodestar-cl"]
      # Opening jumps nowhere.
      ck switchedTo == ""
      ck mock.findCommand("ct/goto-ticks").isNone

      # (d) Pressing the second peer closes the picker and goes to it.
      mock.clearReceivedCommands()
      if options.len == 3:
        options[1].fireEvent("click")
      drainPlatformCallbacks()
      ck not vm.counterpartPicker.val.open
      ck switchedTo == "rec-prysm"
      let goto = mock.findCommand("ct/goto-ticks")
      ck goto.isSome
      ck goto.isSome and goto.get.args{"ticks"}.getInt == 225
      row = panel.rowFor("block-gossip")
      ck row.firstByClass("marker-boundary-chip").attr("aria-expanded") == "false"
      ck row.firstByClass("marker-counterpart-menu").styleOf("display") == "none"
      ck row.allByClass("marker-counterpart-option").len == 0

      # (e) NEGATIVE CONTROL: a 1:1 chip jumps straight to its one
      # counterpart and lists no peer.
      switchedTo = ""
      mock.clearReceivedCommands()
      var one = panel.rowFor("order-processing")
      ck not one.isNil
      let oneChip = one.firstByClass("marker-boundary-chip")
      ck oneChip.textOf == "[order-processing]"
      if not oneChip.isNil:
        oneChip.fireEvent("click")
      drainPlatformCallbacks()
      ck not vm.counterpartPicker.val.open
      one = panel.rowFor("order-processing")
      ck one.firstByClass("marker-boundary-chip").attr("aria-expanded") == "false"
      ck one.firstByClass("marker-counterpart-menu").styleOf("display") == "none"
      ck one.allByClass("marker-counterpart-option").len == 0
      ck panel.allByClass("marker-counterpart-option").len == 0
      ck switchedTo == "rec-receiver"
      let oneGoto = mock.findCommand("ct/goto-ticks")
      ck oneGoto.isSome and oneGoto.get.args{"ticks"}.getInt == 30
      dispose()

proc directionRow(id: int; boundaryId: string;
                  direction: MarkerDirection): MarkerEventRow =
  MarkerEventRow(eventIndex: id, markerId: id, boundaryId: boundaryId,
                 direction: direction, keyText: "k", keyValue: "k" & $id,
                 showValue: "v" & $id, stepId: 100 + id)

suite "the Event Log's Messages rows show a direction with no arrow as its glyph":

  test "a milestone and an unknown direction show their glyph; a sent message shows none":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createEventLogVM(store)
      drainPlatformCallbacks()
      vm.markerRows.val = @[
        directionRow(20, "release-cut", mdMilestone),
        directionRow(21, "legacy-wire", mdUnknown),
        directionRow(22, "order-processing", mdSend)]
      let panel = renderEventLogPanel[MockRenderer, MockNode](MockRenderer(), vm)
      drainPlatformCallbacks()

      # The modifier classes the row carries for the two (the stylesheet
      # masks neither, so the glyph is drawn in the caption colour).
      ck "event-log-message-milestone" in
        panel.rowFor("release-cut").attr("class").split(' ')
      ck "event-log-message-unknown" in
        panel.rowFor("legacy-wire").attr("class").split(' ')

      let milestone = panel.rowFor("release-cut").firstByClass("event-log-message-arrow")
      ck not milestone.isNil
      ck directionDisplayIcon(mdMilestone) == "◆"
      ck milestone.textOf == directionDisplayIcon(mdMilestone)
      ck milestone.attr("role") == "img"
      ck milestone.attr("aria-label") == "Milestone"

      let unknown = panel.rowFor("legacy-wire").firstByClass("event-log-message-arrow")
      ck not unknown.isNil
      ck unknown.textOf == "?"
      ck unknown.attr("aria-label") == "Unknown direction"

      # CONTROL: a sent message's slot is the stylesheet's arrow, no text.
      let sent = panel.rowFor("order-processing").firstByClass("event-log-message-arrow")
      ck not sent.isNil
      ck sent.textOf == ""
      ck sent.attr("aria-label") == "Sent"
      dispose()

whenEveryTestRan "every assertion ran":
  echo "CHECKS: ", checks
  check checks == ExpectedAssertions
