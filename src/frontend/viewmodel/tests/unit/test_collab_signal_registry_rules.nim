## The signal registry's validation rules, case by case, over small
## hand-written inventories: what makes a registry valid, which mistakes it
## names, which rows may be published as view-state operations, and how the
## scanner tells a `Memo` from a `Signal`.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_signal_registry_rules.nim
##
## `test_collab_signal_registry.nim` checks the real registry against the real
## ViewModel sources. These cases use inventories of two fields, so each
## mistake a registry row can make is planted alone and must be named alone.

import std/[os, sequtils, tempfiles, unittest]

import ../../collab/signal_registry

proc field(owner, name: string; kind = vfkSignal): ViewModelField =
  ViewModelField(owner: owner, field: name, kind: kind,
    typeExpr: (if kind == vfkSignal: "Signal[int]" else: "Memo[int]"),
    sourceFile: "probe_vm.nim", line: 1)

proc row(owner, name: string; syncClass: ViewModelSyncClass;
         requiresStableId = false): SignalRegistryEntry =
  SignalRegistryEntry(owner: owner, field: name, syncClass: syncClass,
    rationale: "probe", requiresStableId: requiresStableId)

let
  inventory = @[field("ProbeVM", "selected"),
                field("ProbeVM", "doubled", vfkMemo)]
  goodRows = @[row("ProbeVM", "selected", vscSharedSessionViewState),
               row("ProbeVM", "doubled", vscDerivedNonSignal)]

suite "collaboration signal registry rules":

  test "a registry that classifies every field once, by its kind, is valid":
    let validation = validateRegistry(inventory, goodRows)
    check validation.isValid
    check validation.missing.len == 0

  test "a duplicated row is named and makes the registry invalid":
    let validation = validateRegistry(inventory,
      goodRows & @[row("ProbeVM", "selected", vscRendererLocal)])
    check validation.duplicates == @["ProbeVM.selected"]
    check not validation.isValid

  test "a row for a field that no longer exists is named stale":
    let validation = validateRegistry(inventory,
      goodRows & @[row("ProbeVM", "removedLongAgo", vscRendererLocal)])
    check validation.stale.mapIt(it.fieldPath) == @["ProbeVM.removedLongAgo"]
    check not validation.isValid

  test "a memo must be classified derived, and a signal must not be":
    let memoAsSignal = validateRegistry(inventory, @[goodRows[0],
      row("ProbeVM", "doubled", vscSharedSessionViewState)])
    check memoAsSignal.invalidMemoClasses.mapIt(it.fieldPath) == @["ProbeVM.doubled"]
    check not memoAsSignal.isValid
    let signalAsDerived = validateRegistry(inventory, @[
      row("ProbeVM", "selected", vscDerivedNonSignal), goodRows[1]])
    check signalAsDerived.invalidDerivedSignals.mapIt(it.fieldPath) ==
      @["ProbeVM.selected"]
    check not signalAsDerived.isValid

  test "a module that could not be resolved makes the registry invalid on its own":
    check not RegistryValidation(unresolvedModules: @["probe/missing_vm"]).isValid
    check RegistryValidation().isValid

  test "only shared session view state is published as a view-state operation":
    for syncClass in ViewModelSyncClass:
      check row("ProbeVM", "selected", syncClass).canPublishAsViewStateOperation ==
        (syncClass == vscSharedSessionViewState)

  test "the stable-id list holds exactly the rows that need a stable id":
    let rows = @[row("ProbeVM", "selected", vscSharedSessionViewState,
                     requiresStableId = true),
                 row("ProbeVM", "scrollTop", vscRendererLocal)]
    check stableIdBlockedFields(rows).mapIt(it.fieldPath) == @["ProbeVM.selected"]

  test "the scanner inventories a Memo field as a memo and a Signal field as a signal":
    let root = createTempDir("collab-signal-registry", "")
    defer: removeDir(root)
    createDir(root / "store")
    createDir(root / "viewmodels")
    writeFile(root / "session_vm.nim",
      "type\n  ProbeSessionVM* = ref object\n" &
      "    count*: Signal[int]\n    doubled*: Memo[int]\n")
    writeFile(root / "store" / "replay_data_store.nim",
      "type\n  ProbeStore* = object\n    storeField*: Signal[int]\n")
    writeFile(root / "viewmodels" / "probe_vm.nim", "")
    let fields = discoverViewModelFields(root)
    check fields.filterIt(it.fieldPath == "ProbeSessionVM.count").mapIt(it.kind) ==
      @[vfkSignal]
    check fields.filterIt(it.fieldPath == "ProbeSessionVM.doubled").mapIt(it.kind) ==
      @[vfkMemo]
