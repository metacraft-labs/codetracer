## target_kind_family_test.nim
##
## Two specific kinds dispatch alike only when they describe a target of one
## family. A project kind describes a directory and names a toolchain but no
## ISA; `wasm-module` describes a file and names an ISA but no toolchain. So a
## set holding one of each passes both clash tests (`toolchainAmbiguity` and
## `targetIsaAmbiguity` are empty) although no single target is both.
##
## The rule this pins: `kindsDispatchAlike` refuses a set whose kinds belong to
## different families, whichever family the producer declared for the set.
##
## Control: the wasm crate, `cargo-project` + `wasm-cargo-project`, is two
## descriptions of one directory and must stay compatible.

import std/unittest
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
    for project in ["cargo-project", "noir-project", "wasm-cargo-project"]:
      checkpoint project & " + wasm-module"
      check not kindsDispatchAlike([project, "wasm-module"],
                                   tfProjectDirectory)
