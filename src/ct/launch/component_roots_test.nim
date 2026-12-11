## component_roots_test.nim — the launcher's component search order, and the
## component binary resolved from it.
##
## `collectComponentLevels` mirrors codetracer-launcher's `collectLevels`, and
## both of its callers (the help delegate and the `--ui` dispatch) depend on
## two things these cases pin down: the order of the levels, and
## `CODETRACER_COMPONENTS_ROOT` REPLACING the machine's real user, system and
## distro levels rather than being prepended to them (see the module header).
## `findComponentBinary` walks that order and, within one level, takes the
## lexicographically greatest `<name>@<version>` directory that holds the
## binary.
##
## The cases drive the product's own resolver through the same environment
## variables the launcher honours, against real directories. Each case saves
## the variables it sets and restores them, so no later case in the lane
## inherits a root that has been deleted.
##
## Every assertion helper is a `template` (Verification-Harness-Traps §13): a
## `check` inside a plain `proc` reports the failure and then `[OK]`.
##
## Compile and run (lane `ct-cli-units`):
##   nim c -r --mm:refc src/ct/launch/component_roots_test.nim

import std/[os, random, times, unittest]
import ../../common/assertion_tally
import ./component_roots

const ExpectedAssertions = 12
  ## Written from a run, and asserted against the tally at the end of the file.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

const EnvNames = [componentsRootEnvVar, componentsPathEnvVar, componentDirEnvVar]

proc snapshotEnv(): seq[(string, string, bool)] =
  for n in EnvNames: result.add (n, getEnv(n, ""), existsEnv(n))

proc restoreEnv(saved: seq[(string, string, bool)]) =
  for (n, v, present) in saved:
    if present: putEnv(n, v)
    else: delEnv(n)

proc paths(levels: seq[ComponentLevel]): seq[string] =
  for l in levels: result.add l.path

proc labels(levels: seq[ComponentLevel]): seq[string] =
  for l in levels: result.add l.label

proc installBinary(level, dirName, binName: string): string =
  ## `<level>/<dirName>/bin/<binName>`, the layout `ct install` produces, and
  ## the path of the binary written there.
  result = level / dirName / "bin" / binName
  createDir(result.parentDir)
  writeFile(result, "#!/bin/sh\nexit 0\n")

suite "the component search order":

  setup:
    let saved = snapshotEnv()
    let tmp = getTempDir() / ("ct-component-roots-" & $getCurrentProcessId() &
                              "-" & $epochTime().int64 & "-" & $rand(1 shl 30))
    createDir(tmp)
    for n in EnvNames: delEnv(n)

  teardown:
    restoreEnv(saved)
    removeDir(tmp)

  test "the override REPLACES the user, system and distro levels":
    # Self first (the parent of the bundle the launcher execed), then the
    # override as the user level, then each non-empty CODETRACER_COMPONENTS_PATH
    # segment, and nothing after them: no /usr/local/lib, no /usr/lib.
    putEnv(componentDirEnvVar, tmp / "self-root" / "codetracer-tui@1.0.0")
    putEnv(componentsRootEnvVar, tmp / "root")
    putEnv(componentsPathEnvVar,
           tmp / "extra-a" & "::" & tmp / "extra-b" & ":")
    let levels = collectComponentLevels()
    ckEq levels.paths,
         @[tmp / "self-root", tmp / "root", tmp / "extra-a", tmp / "extra-b"]
    ckEq levels.labels, @["self", "user", "system", "system"]

  test "without the override, the system and distro levels come last":
    putEnv(componentsPathEnvVar, tmp / "extra")
    let levels = collectComponentLevels()
    ck levels.len >= 3
    let tail = levels[^3 .. ^1]
    ckEq tail[0].path, tmp / "extra"
    ckEq tail[0].label, "system"
    ckEq tail[1].path, "/usr/local/lib/codetracer/components/v1"
    ckEq tail[1].label, "system"
    when defined(macosx):
      ckEq tail[2].path, "/Library/Application Support/CodeTracer/components/v1"
    else:
      ckEq tail[2].path, "/usr/lib/codetracer/components/v1"
    ckEq tail[2].label, "distro"

suite "findComponentBinary":

  setup:
    let saved = snapshotEnv()
    let tmp = getTempDir() / ("ct-component-binary-" & $getCurrentProcessId() &
                              "-" & $epochTime().int64 & "-" & $rand(1 shl 30))
    createDir(tmp)
    for n in EnvNames: delEnv(n)
    # The override keeps the machine's own installs out of every case.
    putEnv(componentsRootEnvVar, tmp / "root")

  teardown:
    restoreEnv(saved)
    removeDir(tmp)

  test "within a level, the greatest directory that holds the binary wins":
    let root = tmp / "root"
    discard installBinary(root, "codetracer-tui@1.0.0", "codetracer-tui")
    let wanted = installBinary(root, "codetracer-tui@2.0.0", "codetracer-tui")
    # A greater version without the binary is passed over, and a component
    # whose name merely starts with the wanted one is not a candidate.
    createDir(root / "codetracer-tui@3.0.0")
    discard installBinary(root, "codetracer-tuix@9.0.0", "codetracer-tui")
    ckEq findComponentBinary("codetracer-tui", "codetracer-tui"), wanted

  test "the first level that holds the binary wins over a greater version below it":
    putEnv(componentsPathEnvVar, tmp / "extra")
    let wanted = installBinary(tmp / "root", "codetracer-tui@1.0.0",
                               "codetracer-tui")
    discard installBinary(tmp / "extra", "codetracer-tui@9.0.0",
                          "codetracer-tui")
    ckEq findComponentBinary("codetracer-tui", "codetracer-tui"), wanted

  test "no level holding the binary is an empty answer":
    createDir(tmp / "root" / "codetracer-tui@1.0.0" / "bin")
    ckEq findComponentBinary("codetracer-tui", "codetracer-tui"), ""

whenEveryTestRan "the tally":
  check countedAssertions == ExpectedAssertions
