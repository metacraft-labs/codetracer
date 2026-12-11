## test_web_deployment_contract.nim
##
## The web deployment's small builders and lookups, pinned at the shortest
## value each one takes, which is where the larger suites never look:
##
##   - `absoluteUrl` keeps a fragment of any length. The fragment is where
##     every piece of client state travels (the builder has no query parameter
##     at all), so a one-character fragment still follows a `#`, and only an
##     empty one adds none.
##   - `projectPath` and the entry resolver are inverses at both ends of the
##     slug: a one-character slug stays in front of the id, and a project with
##     no slug is addressed by its id alone and resolves back to that id.
##   - `publishedUrl` answers the row whose id was asked for, in either half of
##     the descriptor, and "" for an id the deployment did not publish.
##   - `languageForOrigin` matches a declared origin whole and exactly,
##     whatever its spelling. The parser keeps every non-empty declared origin
##     of a language the product has, on purpose, and refusing a malformed one
##     is the build-time check's job (`unmatchableLanguageOrigins`), not the
##     lookup's.
##   - `buildIdDefects` reads a body whose first non-blank character is `<` as
##     an HTML document however short it is, and quotes back any other body
##     that is not a build identity.
##
## Everything here is pure: no network, no clock, no host calls. Runs in
## `vm-unit` (C) and `vm-unit-js` (JS via node).
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_web_deployment_contract.nim

import std/[strutils, unittest]

import ../../platform/web_entry
import ../../platform/web_deployment

suite "absoluteUrl keeps the whole fragment":
  test "a one-character fragment follows the '#'":
    check absoluteUrl("https://ide.example.test", "/s/abc", "x") ==
      "https://ide.example.test/s/abc#x"

  test "an empty fragment adds no '#'":
    check absoluteUrl("https://ide.example.test", "/s/abc", "") ==
      "https://ide.example.test/s/abc"

suite "a project's address resolves back to the project it names":
  test "a one-character slug stays in front of the id":
    let path = projectPath("a", "3f9a2c")
    check path == "/p/a-3f9a2c"
    let resolved = resolveEntry(EntryRequest(path: path), LocalState())
    check resolved.form == efProject
    check resolved.verdict == evProjectPointer
    check resolved.projectSlug == "a"
    check resolved.locator == "3f9a2c"

  test "a project with no slug is addressed by its id alone":
    # The resolver reads a locator with no hyphen as all id and no slug, which
    # is what a project whose name produced an empty slug looks like. An
    # address spelled `/p/-3f9a2c` would instead resolve to a project whose id
    # is `-3f9a2c`, which is not this project.
    let path = projectPath("", "3f9a2c")
    check path == "/p/3f9a2c"
    let resolved = resolveEntry(EntryRequest(path: path), LocalState())
    check resolved.form == efProject
    check resolved.projectSlug == ""
    check resolved.locator == "3f9a2c"
    # The pointer object sits under that same address.
    check pointerPath("", "3f9a2c") == "/p/3f9a2c/current.json"

proc twoModulesAndAWorker(): DeploymentDescriptor =
  ## A deployment that published two fetched modules and one worker script,
  ## each under its own address.
  ##
  ## TWO modules, because with one the row whose id matches and the first row
  ## are the same row, and a lookup could answer either without anyone seeing
  ## the difference.
  DeploymentDescriptor(
    origin: "https://ide.example.test",
    modules: @[
      DeployedModule(id: noirCompilerModuleId,
                     url: "/assets/noir_wasm.9f2b1c4d8e7a6b5c.wasm",
                     bytes: 4096,
                     builtFrom: "noir@codetracer abc1234 compiler/wasm"),
      DeployedModule(id: noirTracerModuleId,
                     url: "/assets/noir_tracer_wasm.0a1b2c3d4e5f6071.wasm",
                     bytes: 2048,
                     builtFrom: "noir@codetracer abc1234 compiler/wasm")],
    assets: @[
      PublishedAsset(id: wasmWorkerAssetId,
                     url: "/assets/wasm-worker.1122334455667788.js",
                     bytes: 512)])

suite "publishedUrl answers the row that was asked for":
  test "each id answers its own address, in either half of the descriptor":
    let deployed = twoModulesAndAWorker()
    check publishedUrl(deployed, noirCompilerModuleId) ==
      "/assets/noir_wasm.9f2b1c4d8e7a6b5c.wasm"
    check publishedUrl(deployed, noirTracerModuleId) ==
      "/assets/noir_tracer_wasm.0a1b2c3d4e5f6071.wasm"
    check publishedUrl(deployed, wasmWorkerAssetId) ==
      "/assets/wasm-worker.1122334455667788.js"

  test "an id the deployment did not publish answers the empty string":
    # "" is the answer that means "this file is not there". Any other row's
    # address in its place would send every check that asks "where was this
    # published" to the wrong file, with nothing to say so.
    check publishedUrl(twoModulesAndAWorker(), replayEngineModuleId) == ""
    check publishedUrl(DeploymentDescriptor(), noirCompilerModuleId) == ""

suite "languageForOrigin matches a declared origin whole and exactly":
  test "every origin the parser keeps is matched by exactly itself, however it is spelled":
    # Three declarations a public deployment may not make: plain HTTP on a
    # loopback port, a bare hostname, and a single character. Refusing them is
    # the build-time check's job (`unmatchableLanguageOrigins`, run where the
    # value is written). The parser keeps such rows on purpose, so that a
    # harness serving the bundle over plain HTTP on a loopback origin can
    # still route by host, and the lookup applies no rule of its own about
    # which strings can be hosts. So each declared string is matched by itself
    # and by nothing else.
    let parsed = parseDeploymentDescriptor("""{
      "origin": "https://ide.example.test", "revision": "r",
      "languageOrigins": [
        {"origin": "http://127.0.0.1:8080", "language": "noir"},
        {"origin": "noirstudio.example", "language": "noir"},
        {"origin": "x", "language": "noir"}]}""")
    check declaredLanguageOrigins(parsed) == @[
      "http://127.0.0.1:8080=noir", "noirstudio.example=noir", "x=noir"]
    check languageForOrigin(parsed, "http://127.0.0.1:8080") == "noir"
    check languageForOrigin(parsed, "noirstudio.example") == "noir"
    check languageForOrigin(parsed, "x") == "noir"
    # Whole and exact: a neighbouring string is the language-neutral host.
    check languageForOrigin(parsed, "y") == ""
    check languageForOrigin(parsed, "https://noirstudio.example") == ""
    # And a page that reports no origin at all is the language-neutral host.
    check languageForOrigin(parsed, "") == ""

suite "buildIdDefects reads markup as markup at every length":
  # Each defect is checked by the words that name its class, as
  # `test_platform_web.nim` checks the longer bodies, rather than by the
  # whole sentence: the class is the contract, the wording is prose.

  test "a body that is only '<' is an HTML document, not a malformed identity":
    # The class is decided by the first non-blank character, as it is for a
    # whole entry document. A body cut short after that character is the start
    # of the same answer, and the sentence that applies is the one sending the
    # operator to the deploy rather than to the file.
    for body in ["<", "\n  <  \n"]:
      let defects = buildIdDefects(body, "")
      check defects.len == 1
      check "HTML document" in defects[0]

  test "a one-character body that is not markup is quoted back":
    # The other class at the same length: the body is shown as received, so an
    # operator sees what the host actually served.
    let defects = buildIdDefects("x", "")
    check defects.len == 1
    check "not a build identity" in defects[0]
    check "HTML document" notin defects[0]
    check defects[0].endsWith("got: x")
