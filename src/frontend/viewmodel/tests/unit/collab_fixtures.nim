## Envelope and document builders for the collaboration unit suites that pin
## the reducer's, codec's and session core's observable rules.
##
## Every builder fills the envelope fields the reducer checks before it looks
## at the payload (protocol version, session id, a non-empty op id), so a case
## that wants one of those checks to fire changes exactly that field and
## nothing else. Lamport stamps and actor ids are always explicit at the call
## site: they decide every last-writer-wins outcome, and a default would hide
## which side of a tie a case is on.

import std/[json, sequtils]

import ../../collab/[reducer, types]

const
  FixtureSession* = "session-fixture"
  FixtureAuthority* = "principal-authority"
  FixtureBackendOwner* = "principal-backend"
  FixtureUser* = "principal-user"

proc fixtureDoc*(sessionId = FixtureSession;
                 authority = FixtureAuthority;
                 backendOwner = FixtureBackendOwner): SharedSessionDocument =
  ## A document whose session authority and backend owner are two different
  ## principals, so a case can tell the two roles apart.
  initSharedSessionDocument(
    sessionId = sessionId,
    traceIdentity = "trace-fixture",
    authorityPrincipalId = authority,
    backendOwnerId = backendOwner,
  )

proc envelope*(kind: ViewOpKind;
               opId: string;
               lamport: uint64;
               principalId = FixtureAuthority;
               actorId = "actor-a";
               targetPath = "";
               payload: JsonNode = nil;
               capabilityIds: seq[CapabilityGrantId] = @[];
               sessionId = FixtureSession;
               authorityVersion = 0): ViewOpEnvelope =
  ViewOpEnvelope(
    protocolVersion: CurrentCollabProtocolVersion,
    sessionId: sessionId,
    principalId: principalId,
    actorId: actorId,
    replicaId: actorId & "-replica",
    actorSeq: lamport,
    opId: opId,
    lamport: lamport,
    authorityVersion: authorityVersion,
    capabilityIds: capabilityIds,
    targetPath: targetPath,
    kind: kind,
    payload: if payload.isNil: newJObject() else: payload,
    unknownFields: newJObject(),
  )

proc grantEnvelope*(grantId, subject, opId: string;
                    capabilities: openArray[CapabilityKind];
                    targetPaths: openArray[string];
                    lamport: uint64;
                    issuer = FixtureAuthority;
                    capabilityIds: seq[CapabilityGrantId] = @[]):
                    ViewOpEnvelope =
  envelope(vokGrantCapabilities, opId, lamport,
    principalId = issuer,
    actorId = "actor-issuer",
    targetPath = "capabilityGrants",
    capabilityIds = capabilityIds,
    payload = %*{
      "grantId": grantId,
      "subject": subject,
      "capabilities": capabilities.mapIt($it),
      "targetPaths": @targetPaths,
    })

proc revokeEnvelope*(grantId, opId: string; lamport: uint64;
                     issuer = FixtureAuthority): ViewOpEnvelope =
  envelope(vokRevokeCapabilities, opId, lamport,
    principalId = issuer,
    actorId = "actor-issuer",
    targetPath = "capabilityGrants",
    payload = %*{"grantId": grantId})

proc grantFor*(state: SharedSessionViewState;
               grantId: string): CapabilityGrant =
  ## The grant row with this id; a missing row is a failed precondition of
  ## the case, so it raises rather than returning an empty grant that would
  ## read as "present and unrevoked".
  for grant in state.capabilityGrants:
    if grant.id == grantId:
      return grant
  raise newException(KeyError, "no capability grant " & grantId)

proc statusAfter*(doc: var SharedSessionDocument;
                  op: ViewOpEnvelope): ApplyStatus =
  ## Apply one envelope and keep only the verdict: the cases assert on the
  ## status, and on the reason only where the reason is the promise.
  doc.applyViewOp(op).status

proc applyAll*(ops: openArray[ViewOpEnvelope];
               initial = fixtureDoc()): SharedSessionDocument =
  ## The document a replica holds after receiving `ops` in this order.
  result = initial
  for op in ops:
    discard result.applyViewOp(op)
