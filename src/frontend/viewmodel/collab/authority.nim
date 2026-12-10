## Backend command authority for collaborative sessions.

import std/json

import isonim/core/async_compat

import ../backend/[backend_service, dap_commands]
import ./[peer_binding, reducer, types]

type
  AuditEventKind* = enum
    aekCapabilityGranted,
    aekCapabilityDenied,
    aekCapabilityRevoked,
    aekDriverRequested,
    aekDriverGranted,
    aekDriverReleased,
    aekDriverRevoked,
    aekDebugCommandAccepted,
    aekDebugCommandRejected

  AuditLogEntry* = object
    sequence*: uint64
    kind*: AuditEventKind
    principalId*: PrincipalId
      ## **WHO THE DECISION IS ATTRIBUTED TO, AS THE CONNECTION ESTABLISHED
      ## IT** — the principal bound to the connection the operation arrived
      ## on. The one exception is an operation the session authority
      ## forwarded and that was accepted as forwarded: it is attributed to
      ## the principal the authority vouched for, and `senderPrincipalId`
      ## names the authority. A refused operation is always attributed to its
      ## sender, whatever principal it named.
    senderPeerId*: string
    senderPrincipalId*: PrincipalId
      ## The connection the operation arrived on.
    claimedPrincipalId*: PrincipalId
      ## The principal the operation itself named. Recorded so a refused
      ## operation shows both names; never used for attribution.
    actorId*: ActorId
    opId*: ViewOpId
    grantId*: CapabilityGrantId
    leaseId*: DriverLeaseId
    command*: string
    status*: ApplyStatus
    reason*: string

  QueuedBackendCommand* = object
    sequence*: uint64
    opId*: ViewOpId
    principalId*: PrincipalId
    actorId*: ActorId
    leaseId*: DriverLeaseId
    command*: string
    args*: JsonNode

  BackendCommandAuthority* = ref object
    backendOwnerId*: PrincipalId
    backend*: BackendService
    nextSequence*: uint64
    inFlight*: bool
    pending*: seq[QueuedBackendCommand]
    acceptedCommands*: seq[QueuedBackendCommand]
    auditLog*: seq[AuditLogEntry]

const DriverOnlyDebugCommands* = [
  "next",
  "stepIn",
  "stepOut",
  "continue",
  "stepBack",
  "reverseContinue",
  "ct/reverseStepIn",
  "ct/reverseStepOut",
  "ct/calltrace-jump",
  "ct/event-jump",
  "ct/source-line-jump",
  "ct/source-call-jump",
  "ct/local-step-jump",
  "ct/trace-jump",
  "ct/timeline-seek",
  "ct/flow-jump",
  "ct/mcr-restore-at",
  "ct/live-restore-at",
  "ct/mcr-live-step",
  "ct/seek-to-geid",
]

proc newBackendCommandAuthority*(backendOwnerId: PrincipalId;
                                 backend: BackendService):
                                 BackendCommandAuthority =
  BackendCommandAuthority(
    backendOwnerId: backendOwnerId,
    backend: backend,
    pending: @[],
    acceptedCommands: @[],
    auditLog: @[],
  )

proc containsString(items: openArray[string]; value: string): bool =
  for item in items:
    if item == value:
      return true

proc payloadStr(op: ViewOpEnvelope; key: string): string =
  if op.payload.isNil: "" else: op.payload{key}.getStr("")

proc driverLeaseId*(op: ViewOpEnvelope): DriverLeaseId =
  op.payloadStr("leaseId")

proc grantId(op: ViewOpEnvelope): CapabilityGrantId =
  if op.payload.isNil: "" else: op.payload{"grantId"}.getStr(op.payload{"id"}.getStr(""))

proc canonicalDebugCommand*(command: string): string =
  case command
  of "stepOver": "next"
  of "reverseStepOver": "stepBack"
  else: command

proc debugCommandName*(op: ViewOpEnvelope): string =
  canonicalDebugCommand(op.payloadStr("command"))

proc isDriverOnlyDebugCommand*(command: string): bool =
  DriverOnlyDebugCommands.containsString(canonicalDebugCommand(command))

proc debugCommandArgs(op: ViewOpEnvelope): JsonNode =
  if op.payload.isNil:
    return newJObject()
  let args = op.payload{"args"}
  if args.isNil: newJObject() else: args

proc attributedPrincipal(sender: PeerIdentity;
                         op: ViewOpEnvelope;
                         status: ApplyStatus): PrincipalId =
  ## The principal an audit entry or a queued command is recorded under.
  ##
  ## The sender's own, unless the operation was accepted although it named
  ## somebody else — which `peer_binding.checkSenderBinding` allows only for
  ## an operation the session authority forwarded. A refused operation is
  ## never recorded under the name it used.
  if status == asRejected or op.principalId == sender.principalId:
    sender.principalId
  else:
    op.principalId

proc appendAudit(authority: BackendCommandAuthority;
                 kind: AuditEventKind;
                 sender: PeerIdentity;
                 op: ViewOpEnvelope;
                 status: ApplyStatus;
                 reason = "") =
  if authority.isNil:
    return
  authority.nextSequence.inc
  authority.auditLog.add AuditLogEntry(
    sequence: authority.nextSequence,
    kind: kind,
    principalId: attributedPrincipal(sender, op, status),
    senderPeerId: sender.peerId,
    senderPrincipalId: sender.principalId,
    claimedPrincipalId: op.principalId,
    actorId: op.actorId,
    opId: op.opId,
    grantId: op.grantId,
    leaseId: op.driverLeaseId,
    command: op.debugCommandName,
    status: status,
    reason: reason,
  )

proc auditViewOp*(authority: BackendCommandAuthority;
                  sender: PeerIdentity;
                  op: ViewOpEnvelope;
                  result: ApplyResult) =
  ## Record the decision on `op`, received on the connection bound to
  ## `sender`, for the kinds the audit trail covers (capability, driver and
  ## debug-command decisions).
  let kind =
    case op.kind
    of vokGrantCapabilities:
      if result.status == asRejected: aekCapabilityDenied else: aekCapabilityGranted
    of vokRevokeCapabilities:
      if result.status == asRejected: aekCapabilityDenied else: aekCapabilityRevoked
    of vokRequestDriver:
      aekDriverRequested
    of vokGrantDriver:
      aekDriverGranted
    of vokReleaseDriver:
      aekDriverReleased
    of vokRevokeDriver:
      aekDriverRevoked
    of vokDebugCommand:
      if result.status == asRejected: aekDebugCommandRejected else: aekDebugCommandAccepted
    else:
      return
  authority.appendAudit(kind, sender, op, result.status, result.reason)

proc processQueue(authority: BackendCommandAuthority) =
  if authority.isNil or authority.backend.isNil or authority.inFlight:
    return
  if authority.pending.len == 0:
    return

  let command = authority.pending[0]
  authority.pending.delete(0)
  authority.inFlight = true
  authority.acceptedCommands.add command
  let fut = authority.backend.send(command.command, command.args)
  let a = authority
  async_compat.onComplete(fut,
    onSuccess = proc(response: JsonNode) =
      a.inFlight = false
      a.processQueue(),
    onError = proc(msg: string) =
      a.inFlight = false
      a.processQueue(),
  )

proc enqueueBackendCommand(authority: BackendCommandAuthority;
                           sender: PeerIdentity;
                           op: ViewOpEnvelope) =
  authority.nextSequence.inc
  authority.pending.add QueuedBackendCommand(
    sequence: authority.nextSequence,
    opId: op.opId,
    principalId: attributedPrincipal(sender, op, asApplied),
    actorId: op.actorId,
    leaseId: op.driverLeaseId,
    command: op.debugCommandName,
    args: op.debugCommandArgs,
  )
  authority.processQueue()

proc submitDebugCommand*(authority: BackendCommandAuthority;
                         document: var SharedSessionDocument;
                         sender: PeerIdentity;
                         op: ViewOpEnvelope): ApplyResult =
  ## Decide a debug command received on the connection bound to `sender`
  ## (the backend owner's own commands pass its local identity), audit the
  ## decision and queue an accepted command for the backend.
  ##
  ## The command is checked against the connection before anything else
  ## (`peer_binding.checkSenderBinding`): `vokDebugCommand` is authorized by
  ## the principal it names and by that principal's driver lease, so a
  ## command naming the driver from another peer's connection is refused, and
  ## audited as that peer's.
  if op.kind != vokDebugCommand:
    return rejected("not a debug command")

  let binding = document.state.checkSenderBinding(sender, op.principalId)
  if binding.status == asRejected:
    result = binding
    authority.auditViewOp(sender, op, result)
    return

  let command = op.debugCommandName
  if command.len == 0:
    result = rejected("missing debug command")
    authority.auditViewOp(sender, op, result)
    return
  if not command.isValidDapCommand:
    result = rejected("invalid debug command")
    authority.auditViewOp(sender, op, result)
    return
  if not command.isDriverOnlyDebugCommand:
    result = rejected("debug command is not driver-authorized in M4")
    authority.auditViewOp(sender, op, result)
    return

  result = document.applyViewOp(op)
  authority.auditViewOp(sender, op, result)
  if result.status notin {asRejected, asDuplicate}:
    authority.enqueueBackendCommand(sender, op)

proc submitViewOp*(authority: BackendCommandAuthority;
                   document: var SharedSessionDocument;
                   sender: PeerIdentity;
                   op: ViewOpEnvelope): ApplyResult =
  ## The session authority's entry point for an operation received on the
  ## connection bound to `sender`.
  ##
  ## A debug command goes through `submitDebugCommand`. Any other operation
  ## is held to the connection first (`peer_binding.checkSenderBinding`),
  ## then reduced into `document`, and the decision is audited against
  ## `sender`. `authority` may be nil only for operations other than debug
  ## commands: nothing is audited then. An accepted debug command is queued
  ## on `authority`, so it needs one.
  if op.kind == vokDebugCommand:
    return authority.submitDebugCommand(document, sender, op)
  result = document.state.checkSenderBinding(sender, op.principalId)
  if result.status != asRejected:
    result = document.applyViewOp(op)
  authority.auditViewOp(sender, op, result)
