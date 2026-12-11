## test_wasm_registry_contract.nim
##
## Two edges of the wasm registry's lookup helpers. The registry suite
## (`test_platform_wasm_modules.nim`) reaches both only through `resolve`,
## where neither edge changes the answer it checks:
##
##   - `find` answers -1, the documented "no module", for a command the
##     registry does not hold, and matches the bare name exactly;
##   - `subcommandOf` reads an empty argument as an argument rather than as a
##     flag, and does not fail on it: a flag is recognised by its first
##     character, and an empty string has none.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node); nothing here depends
## on the backend.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_wasm_registry_contract.nim

import std/unittest

import ../../platform/wasm_registry

let nargo = WasmModule(
  command: "nargo",
  moduleId: WasmModuleId("noir-toolchain@1"),
  displayName: "the Noir toolchain",
  subcommands: @["trace", "compile", "test"],
  builtFrom: "noir@codetracer tooling/tracer_wasm")

let ctPrint = WasmModule(
  command: "ct-print",
  moduleId: WasmModuleId("ct-print@1"),
  displayName: "ct-print",
  subcommands: @[],
  builtFrom: "codetracer@dev src/ct")

let registry = WasmRegistry(modules: @[nargo, ctPrint])

suite "find answers an index or -1":
  test "a command the registry holds answers its position":
    check registry.find("nargo") == 0
    check registry.find("ct-print") == 1

  test "a command the registry does not hold answers -1":
    # -1 is the documented "no module" answer, and callers compare against it.
    check registry.find("docker") == -1
    check WasmRegistry(modules: @[]).find("nargo") == -1

  test "the match is on the exact bare name":
    # No basename fallback and no case folding: a project's own
    # `tools/nargo` is not the studio's module.
    check registry.find("tools/nargo") == -1
    check registry.find("Nargo") == -1

suite "subcommandOf reads an empty argument safely":
  test "an empty argument is not a flag, and reading it does not fail":
    check subcommandOf(@[""]) == ""
    check subcommandOf(@["--silence-warnings", ""]) == ""

  test "flags are skipped and the first other argument is the subcommand":
    check subcommandOf(@["--silence-warnings", "trace"]) == "trace"
    check subcommandOf(@["--", "trace"]) == ""
