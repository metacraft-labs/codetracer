## Protocol-version compatibility, the diagnostics exporter and the runtime
## roles, case by case.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_compat_diagnostics.nim
##
## The diagnostics cases export into a fresh temporary directory and remove it
## again; the one case about the default output root writes under the system
## temporary directory, which is that default, and removes what it wrote
## before it asserts anything.

import std/[json, os, strutils, tempfiles, unittest]

import ../../collab/[compat, diagnostics, runtime_role, types]
import collab_fixtures

proc envelopeJson(extra: JsonNode = nil): JsonNode =
  ## A current-protocol envelope written out field by field, so a case can add
  ## fields the codec does not know without going through the codec.
  result = %*{
    "protocolVersion": CurrentCollabProtocolVersion,
    "sessionId": FixtureSession,
    "principalId": FixtureAuthority,
    "actorId": "actor-a",
    "replicaId": "actor-a-replica",
    "actorSeq": 1,
    "opId": "op-1",
    "lamport": 1,
    "capabilityIds": [],
    "targetPath": "focusedPanelId",
    "kind": "vokSetFocusedPanel",
    "payload": {"panelId": "panel-a"},
  }
  if not extra.isNil:
    for key, value in extra:
      result[key] = value

suite "collaboration protocol compatibility":

  test "a future version is forwarded, the current one applied, an older one refused":
    var future = envelopeJson()
    future["protocolVersion"] = %(CurrentCollabProtocolVersion + 1)
    check compatibilityDecision(future).kind == cdkForwardOnly
    check compatibilityDecision(envelopeJson()).kind == cdkApplyLocally
    var older = envelopeJson()
    older["protocolVersion"] = %(CurrentCollabProtocolVersion - 1)
    check compatibilityDecision(older).kind == cdkReject

  test "a version is labelled by its distance from the current one":
    check protocolVersionLabel(CurrentCollabProtocolVersion) == "current"
    check protocolVersionLabel(CurrentCollabProtocolVersion + 2) == "future+2"
    check protocolVersionLabel(CurrentCollabProtocolVersion - 1) == "legacy-1"
    check protocolVersionLabel(CurrentCollabProtocolVersion - 3) == "legacy-3"

  test "only the fields outside the envelope schema are counted as unknown":
    check unknownEnvelopeFieldCount(envelopeJson()) == 0
    check unknownEnvelopeFieldCount(envelopeJson(
      %*{"futureEnvelopeField": {"nested": true}, "futureScalar": 7})) == 2
    check compatibilityDecision(envelopeJson(
      %*{"futureScalar": 7})).unknownFieldCount == 1

  test "an unknown field must come back with its value, not just its name":
    let before = envelopeJson(%*{"futureScalar": 7})
    check preservesSafeUnknownEnvelopeFields(before, before)
    check not preservesSafeUnknownEnvelopeFields(before,
      envelopeJson(%*{"futureScalar": 8}))
    check not preservesSafeUnknownEnvelopeFields(before, envelopeJson())
    expect ValueError:
      assertSafeUnknownFieldsPreserved(before, envelopeJson(%*{"futureScalar": 8}))

  test "a missing or non-object original has no unknown fields to lose":
    check preservesSafeUnknownEnvelopeFields(nil, envelopeJson())
    check preservesSafeUnknownEnvelopeFields(newJNull(), envelopeJson())
    check preservesSafeUnknownEnvelopeFields(%*[1, 2], envelopeJson())
    check not preservesSafeUnknownEnvelopeFields(
      envelopeJson(%*{"futureScalar": 7}), newJNull())

suite "collaboration diagnostics export":

  test "the artifact directory sits directly under the output root, whatever the test is called":
    # The output root is one level inside the temporary directory, so a name
    # that did climb out of it would still land somewhere this case removes.
    let scratch = createTempDir("collab-diagnostics", "")
    defer: removeDir(scratch)
    let root = scratch / "out"
    for testName in ["suite/case with spaces", "../escape", "a\\b"]:
      let exported = exportCollabDiagnostics(root, testName, ["op-1 applied"],
        fixtureDoc().snapshot)
      check exported.outputDir.parentDir == root
      check fileExists(exported.protocolLogPath)
    check exportCollabDiagnostics(root, "suite/case", [],
      fixtureDoc().snapshot).outputDir == root / "suite_case"

  test "an empty test name still gets a directory of its own":
    let root = createTempDir("collab-diagnostics", "")
    defer: removeDir(root)
    let exported = exportCollabDiagnostics(root, "", ["op-1 applied"],
      fixtureDoc().snapshot)
    check exported.outputDir == root / "collab-diagnostics"
    check exported.outputDir != root

  test "with no output root the artifacts go to the system temporary directory":
    let name = "collab-diagnostics-default-root-" & $getCurrentProcessId()
    let exported = exportCollabDiagnostics("", name, ["op-1 applied"],
      fixtureDoc().snapshot)
    let wroteUnderTemp = exported.outputDir == getTempDir() / name
    let isAbsolute = exported.outputDir.isAbsolute
    removeDir(exported.outputDir)
    check isAbsolute
    check wroteUnderTemp

  test "the protocol log holds one entry per line":
    let root = createTempDir("collab-diagnostics", "")
    defer: removeDir(root)
    let exported = exportCollabDiagnostics(root, "protocol-lines",
      ["deliver op-1 to peer-a => asApplied", "deliver op-2 to peer-b => asRejected"],
      fixtureDoc().snapshot)
    check readFile(exported.protocolLogPath) ==
      "deliver op-1 to peer-a => asApplied\ndeliver op-2 to peer-b => asRejected\n"
    check exported.artifactPaths == @[exported.protocolLogPath,
      exported.snapshotPath, exported.manifestPath]

suite "collaboration runtime roles":

  test "a standalone session and the backend owner own and drive the backend; a collaborator does neither":
    check ownsBackend(vrrStandalone)
    check ownsBackend(vrrBackendOwner)
    check not ownsBackend(vrrCollaborator)
    check mayIssueBackendCommands(vrrStandalone)
    check mayIssueBackendCommands(vrrBackendOwner)
    check not mayIssueBackendCommands(vrrCollaborator)

  test "every collaborative role accepts backend snapshots; a standalone session needs none":
    check acceptsBackendSnapshots(vrrBackendOwner)
    check acceptsBackendSnapshots(vrrCollaborator)
    check not acceptsBackendSnapshots(vrrStandalone)
