## The collaboration codec's wire contract: the defaults a missing field
## decodes to, the clocks that do not fit a signed JSON integer, the unknown
## names a newer peer may send, and the canonical order a snapshot is written
## in.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_codec_contract.nim
##
## Every default asserted here is a value an OLDER peer's message decodes to
## when it omits a field a newer peer added, so changing one changes how two
## released versions talk to each other.

import std/[json, sequtils, unittest]

import ../../collab/[capabilities, codec, types]
import collab_fixtures

suite "collaboration codec contract":

  test "a clock past the signed range survives the wire as a decimal string":
    let huge = CollabStamp(lamport: high(uint64), actorId: "actor-z")
    let wire = huge.toJson
    check wire["lamport"].kind == JString
    check parseStamp(wire) == huge

    var op = envelope(vokSetRegister, "op-huge", high(uint64) - 1)
    op.actorSeq = high(uint64)
    let parsed = parseViewOpEnvelope(op.toJson)
    check parsed.lamport == high(uint64) - 1
    check parsed.actorSeq == high(uint64)

    check parseStamp(%*{"lamport": "42", "actorId": "a"}).lamport == 42'u64
    # A clock that is not a number reads as the zero clock, not as an error.
    check parseStamp(%*{"lamport": "soon", "actorId": "a"}).lamport == 0'u64

  test "an envelope that omits a field decodes to the documented default":
    let bare = parseViewOpEnvelope(%*{
      "opId": "op-bare",
      "kind": "vokSetRegister",
    })
    check bare.protocolVersion == CurrentCollabProtocolVersion
    check bare.authorityVersion == 0
    check bare.payload.kind == JObject
    check bare.payload.len == 0
    check bare.capabilityIds.len == 0

    let versioned = parseViewOpEnvelope(%*{
      "opId": "op-versioned",
      "kind": "vokAcceptTextUpdate",
      "authorityVersion": 5,
      "protocolVersion": CurrentCollabProtocolVersion + 1,
    })
    check versioned.authorityVersion == 5
    check versioned.protocolVersion == CurrentCollabProtocolVersion + 1

  test "unknownFields holds exactly the fields the codec does not decode":
    var op = envelope(vokAddWatch, "op-unknown", 3,
      targetPath = "statePane.watchExpressions",
      capabilityIds = @["grant-a"],
      authorityVersion = 2,
      payload = %*{"watchId": "w1"})
    var wire = op.toJson
    wire["futureEnvelopeField"] = %*{"preserve": true}
    wire["futureScalar"] = %"kept"

    let parsed = parseViewOpEnvelope(wire)
    var unknownKeys: seq[string] = @[]
    for key, _ in parsed.unknownFields:
      unknownKeys.add key
    check unknownKeys == @["futureEnvelopeField", "futureScalar"]

    # Every key on the wire is either decoded into a typed slot or carried
    # as unknown, never both and never neither.
    let again = parsed.toJson
    var wireKeys, againKeys: seq[string]
    for key, _ in wire:
      wireKeys.add key
    for key, _ in again:
      againKeys.add key
    check againKeys.len == wireKeys.len
    for key in wireKeys:
      check again.hasKey(key)
      check again[key] == wire[key]

  test "an unknown capability name decodes to observe, never to a privilege":
    var wire = fixtureDoc().state.toJson
    wire["capabilityGrants"] = %*[{
      "id": "grant-from-the-future",
      "subject": FixtureUser,
      "issuer": FixtureAuthority,
      "capabilities": ["capManageWatches", "capRewriteHistory"],
      "targetPaths": [],
      "addOpId": "op-future",
      "revokedByOpId": "",
    }]
    let decoded = parseSharedSessionViewState(wire)
    check decoded.capabilityGrants.len == 1
    check decoded.capabilityGrants[0].capabilities ==
      @[capManageWatches, capObserve]
    for cap in CapabilityKind:
      if cap notin {capObserve, capManageWatches}:
        check not decoded.hasLiveCapability(FixtureUser, cap)

  test "unknown kinds decode to the most neutral member of their enum":
    var wire = fixtureDoc().state.toJson
    wire["layout"] = %*[{"id": "panel-future", "kind": "lpkHologram",
                         "addTags": ["op-1"]}]
    wire["principals"] = %*[{"id": "p-future", "kind": "pkAlien",
                             "displayName": "?"}]
    let decoded = parseSharedSessionViewState(wire)
    check decoded.layout.len == 1
    check decoded.layout[0].kind == lpkCustom
    check decoded.principals[0].kind == pkUser

  test "a state that omits fields decodes to the documented defaults":
    let empty = parseSharedSessionViewState(newJObject())
    check empty.schemaVersion == CurrentCollabSchemaVersion
    check empty.revision == 0'u64
    check empty.capabilityGrants.len == 0

    let snapshot = parseSharedSessionSnapshot(%*{"state": {}})
    check snapshot.schemaVersion == CurrentCollabSchemaVersion
    check snapshot.state.schemaVersion == CurrentCollabSchemaVersion

    var wire = fixtureDoc().state.toJson
    wire["backendSnapshots"] = %*[{"family": "debugger",
                                   "ownerId": FixtureBackendOwner,
                                   "backendEpoch": 3}]
    let withBackend = parseSharedSessionViewState(wire)
    check withBackend.backendSnapshots.len == 1
    check withBackend.backendSnapshots[0].backendEpoch == 3'u64
    check not withBackend.backendSnapshots[0].payload.isNil
    check withBackend.backendSnapshots[0].payload == newJObject()

  test "a snapshot lists its applied op ids in one canonical order":
    let state = fixtureDoc().state
    let one = SharedSessionSnapshot(schemaVersion: CurrentCollabSchemaVersion,
      documentRevision: 2, state: state, appliedOpIds: @["op-b", "op-a"])
    let other = SharedSessionSnapshot(schemaVersion: CurrentCollabSchemaVersion,
      documentRevision: 2, state: state, appliedOpIds: @["op-a", "op-b"])
    check one.toJson == other.toJson
    check one.toJson["appliedOpIds"].getElems.mapIt(it.getStr) ==
      @["op-a", "op-b"]
