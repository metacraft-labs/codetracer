## target_kind_family_test.nim
##
## Two specific kinds dispatch alike only when they describe a target of one
## family. A project kind describes a directory and names a toolchain but no
## ISA; `wasm-module` describes a file and names an ISA but no toolchain. So a
## set holding one of each passes both clash tests (`toolchainAmbiguity` and
## `targetIsaAmbiguity` are empty) although no single target is both.
##
## The rule this pins: `kindsDispatchAlike` refuses a set whose kinds belong to
## different families, whichever family the producer declared for the set, and
## the wire verdict (`understand`), which is built on it, refuses the set
## before anything is dispatched.
##
## Control: the wasm crate, `cargo-project` + `wasm-cargo-project`, is two
## descriptions of one directory and must stay compatible.
##
## Every case uses only what `target_assessment` exported before the family
## rule existed, so the suite compiles against a tree without the rule and
## fails there by assertion. The family table itself, and the parity between
## the wire verdict and `ct record`'s local refusal over every pair of
## understood kinds, are pinned in `target_axes_test.nim`.
##
## Run: nim c -r src/tests/cli/target_kind_family_test.nim (the `cli-record`
## lane runs it, and `src/ct_test/release_gate.nim` registers it).

import std/[strutils, unittest]
import ../../common/target_assessment

suite "kinds of different families never dispatch alike":
  test "control: the wasm crate is one directory described twice":
    check kindsDispatchAlike(["cargo-project", "wasm-cargo-project"],
                             tfProjectDirectory)

  test "a project kind beside wasm-module is refused (directory declared)":
    check not kindsDispatchAlike(["noir-project", "wasm-module"],
                                 tfProjectDirectory)

  test "a project kind beside wasm-module is refused (file declared)":
    check not kindsDispatchAlike(["noir-project", "wasm-module"],
                                 tfSingleFile)

  test "every project kind beside wasm-module is refused":
    # The ten manifest kinds and the wasm crate's own kind: every kind that
    # describes a project directory.
    var projectKinds = @[KindWasmCargoProject]
    for row in ProjectMarkerKinds:
      projectKinds.add(row.kind)
    check projectKinds.len == 11
    for project in projectKinds:
      checkpoint project & " + wasm-module"
      check not kindsDispatchAlike([project, KindWasmModule],
                                   tfProjectDirectory)
      # The producer's spelling order carries no meaning (the kind is a set).
      check not kindsDispatchAlike([KindWasmModule, project],
                                   tfProjectDirectory)
      if project != KindWasmCargoProject:
        # A manifest kind names a toolchain and no ISA, so beside
        # `wasm-module` both other clash tests pass and only the family rule
        # can refuse the pair. Checked so that this case keeps testing that
        # rule, and not one of the other two, if a table changes.
        let pair = TargetKind(specific: @[project, KindWasmModule],
                              family: tfProjectDirectory)
        check toolchainAmbiguity(pair).len == 0
        check targetIsaAmbiguity(pair).len == 0

  test "the pair is refused whichever family the producer declared":
    for declared in TargetFamily:
      checkpoint "declared " & token(declared)
      check not kindsDispatchAlike([KindNoirProject, KindWasmModule],
                                   declared)
    # ... while the control stays compatible under every declaration: the
    # rule compares the kinds with each other, not with the declaration.
    for declared in TargetFamily:
      checkpoint "control, declared " & token(declared)
      check kindsDispatchAlike([KindCargoProject, KindWasmCargoProject],
                               declared)

  test "the wire verdict refuses the pair before dispatch, naming both kinds and the producer":
    # `understand` is what `ct record` applies to a kind set a
    # PATH-discovered recognizer sends; `ok == false` makes it exit before a
    # recorder is chosen. It answered `krCompatible` (proceed, print nothing)
    # for this set, dispatching to the Noir toolchain and the wasm ISA.
    let pair = TargetKind(specific: @[KindNoirProject, KindWasmModule],
                          family: tfProjectDirectory)
    let verdict = pair.understand(UnderstoodSpecificKinds,
                                  "ct-native-replay/9.9.9")
    check verdict.status == krAmbiguous
    check not verdict.ok
    check verdict.token == ""
    check verdict.candidates == @[KindNoirProject, KindWasmModule]
    check KindNoirProject in verdict.diagnostic
    check KindWasmModule in verdict.diagnostic
    check "ct-native-replay/9.9.9" in verdict.diagnostic
    # The control on the same path: one directory described twice proceeds,
    # silently, exactly as before.
    let wasmCrate = TargetKind(
      specific: @[KindCargoProject, KindWasmCargoProject],
      family: tfProjectDirectory)
    let compatible = wasmCrate.understand(UnderstoodSpecificKinds,
                                          "ct-native-replay/9.9.9")
    check compatible.status == krCompatible
    check compatible.ok
    check compatible.diagnostic == ""
