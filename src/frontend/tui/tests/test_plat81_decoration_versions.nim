## test_plat81_decoration_versions.nim — PLAT-81: a plugin's decorations name
## the document version they were computed against, and the front ends
## reconcile them through the editor core's `pkPluginDecorations` rule
## (Extensibility-Model.md §11.4.5, `srTextDerived`) instead of drawing them
## on whatever text is current.
##
## Driven against `host/plugin_panes`, the module the terminal, GPUI and the
## desktop all read decorations through, with the sets placed on a supervisor
## slot as `applyMessage` stores them. No plugin process: what is under test
## is the decision the front ends draw, not the wire (the protocol suite
## grades the wire's `version` requirement).

import std/[json, tables, unittest]

import codetracer_embed
import editor/[change_set, document_version, reconcile]
import plugin_host/supervisor
import viewmodels/editor_vm
import ../../host/plugin_processes
import ../../host/plugin_panes

const
  Doc = "/src/main.nim"
  Text = "alpha\nbeta\ngamma\n"
    ## `beta` is bytes 6 ..< 10, on line 2.

proc rig(): tuple[sup: Supervisor; slot: PluginSlot; panes: PluginPanes] =
  let sup = newSupervisor("tui")
  let slot = PluginSlot(id: "acme-tools.metrics", enabled: true, active: true)
  sup.slots[slot.id] = slot
  (sup: sup, slot: slot, panes: newPluginPanes(SessionPlugins(sup: sup)))

proc push(r: var tuple[sup: Supervisor; slot: PluginSlot; panes: PluginPanes];
          version: int; items: JsonNode) =
  ## What `applyMessage` does with a `decorations` message.
  inc r.sup.decorationSerial
  r.slot.decorations[Doc] = DecorationSet(version: version, items: items,
                                          serial: r.sup.decorationSerial)

let ranged = %*{"line": 2, "from": 6, "to": 10, "glyph": "◆", "text": "beta"}
let lineOnly = %*{"line": 3, "glyph": "◆", "text": "gamma"}

suite "PLAT-81 §11.4.5: version-stamped plugin decorations":

  test "the rule is the editor core's, and it is srTextDerived":
    check staleRule(pkPluginDecorations) == srTextDerived

  test "a replay's source: a set at InitialVersion is drawn where it was sent":
    var r = rig()
    r.push(0, %*[ranged, lineOnly])
    let ds = r.panes.decorationsFor(Doc)
    check ds.len == 2
    check ds[0].line == 2 and ds[0].text == "beta"
    check ds[1].line == 3 and ds[1].text == "gamma"
    check r.panes.decorationStaleness.total(roDropped) == 0

  test "a set naming a version a replay's source never had is not drawn":
    var r = rig()
    r.push(4, %*[ranged, lineOnly])
    check r.panes.decorationsFor(Doc).len == 0
    check r.panes.decorationStaleness.count(pkPluginDecorations, roDropped) == 2
    check r.panes.decorationStaleness.reasonCount(drVersionForgotten) == 2

  test "an edit outside a ranged item moves it; a line-only item is dropped":
    var r = rig()
    r.push(0, %*[ranged, lineOnly])
    var tl = initVersionedDocument(Text)
    discard tl.applyChanges(changeSet(Text.len, 0, 0, "new\n"))
    let ds = r.panes.decorationsFor(Doc, tl)
    check ds.len == 1
    check ds[0].line == 3 and ds[0].text == "beta"
    let rep = r.panes.decorationStaleness
    check rep.count(pkPluginDecorations, roMapped) == 1
    check rep.count(pkPluginDecorations, roDropped) == 1
    check rep.reasonCount(drEvidenceEdited) == 1

  test "an edit inside a ranged item drops it, and the drop is counted":
    var r = rig()
    r.push(0, %*[ranged])
    var tl = initVersionedDocument(Text)
    discard tl.applyChanges(changeSet(Text.len, 7, 8, "E"))
    check r.panes.decorationsFor(Doc, tl).len == 0
    check r.panes.decorationStaleness.count(pkPluginDecorations, roDropped) == 1
    check r.panes.decorationStaleness.reasonCount(drEvidenceEdited) == 1

  test "a set re-pushed at the current version is drawn where it was sent":
    var r = rig()
    var tl = initVersionedDocument(Text)
    discard tl.applyChanges(changeSet(Text.len, 0, 0, "new\n"))
    r.push(int(tl.version), %*[lineOnly])
    let ds = r.panes.decorationsFor(Doc, tl)
    check ds.len == 1 and ds[0].line == 3
    check r.panes.decorationStaleness.count(pkPluginDecorations, roApplied) == 1

  test "a set is decided once per version, however many frames draw it":
    var r = rig()
    r.push(0, %*[ranged])
    var tl = initVersionedDocument(Text)
    discard tl.applyChanges(changeSet(Text.len, 0, 0, "new\n"))
    for _ in 0 ..< 5:
      check r.panes.decorationsFor(Doc, tl).len == 1
    check r.panes.decorationStaleness.total(pkPluginDecorations) == 1
    discard tl.applyChanges(changeSet(tl.text.len, 0, 0, "more\n"))
    let ds = r.panes.decorationsFor(Doc, tl)
    check ds.len == 1 and ds[0].line == 4
    check r.panes.decorationStaleness.total(pkPluginDecorations) == 2

  test "a range outside the text it names is dropped, never clamped":
    var r = rig()
    r.push(0, %*[{"line": 1, "from": 0, "to": 999, "text": "too far"}])
    var tl = initVersionedDocument(Text)
    discard tl.applyChanges(changeSet(Text.len, 0, 0, "x"))
    check r.panes.decorationsFor(Doc, tl).len == 0
    check r.panes.decorationStaleness.count(pkPluginDecorations, roDropped) == 1

suite "PLAT-81 §11.4.4: how a plugin learns the version":

  test "the editor ViewModel's documentVersions, 0 for a document never edited":
    createRoot proc(disposeRoot: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createEditorVM(createReplayDataStore(mock.toBackendService()))
      check vm.documentVersion(Doc) == 0
      vm.setDocumentVersion(Doc, 3)
      check vm.documentVersion(Doc) == 3
      check vm.documentVersions.val.len == 1
      vm.setDocumentVersion("", 9)
      vm.setDocumentVersion(Doc, -1)
      check vm.documentVersions.val.len == 1
      check vm.documentVersion(Doc) == 3
      disposeRoot()
