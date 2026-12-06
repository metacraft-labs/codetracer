## sync/sync_publisher.nim
##
## `SyncPublisher` — observes every mirrored signal of a primary session
## (`synced_signals`) and publishes what changed as REVISIONED BATCHES.
##
## One reactive change usually writes several signals (a move writes the
## debugger state, the timeline, the locals' loading state, …). The publisher
## collects the changes, latest value per signal, and cuts one batch per turn
## of the host's event loop: a mirror then applies the whole move at once and
## never shows a panel from before it beside a panel from after it
## (ViewModel-State-Mirroring.md, "Consistency Across Messages"). Each batch
## carries the session's id and a revision one higher than the last, so a
## mirror can tell a stale or out-of-order message from the next one.
##
## A newly attached mirror is brought up to date with `snapshot`, which
## carries every signal at the current revision; the batches after it follow
## from there.
##
## Wire format:
##
##   {"type": "signal-batch",    "session": id, "revision": n, "batch": [{"key", "value"}, …]}
##   {"type": "signal-snapshot", "session": id, "revision": n, "batch": [{"key", "value"}, …]}
##
## Both carry `"collab"`, the session's shared VIEW DOCUMENT (the chosen tabs,
## the expanded rows, the watches), when there is one: a snapshot always, a
## batch when the document changed since the last batch. See `collabPending`.
##
## Works on both the C and JS backends.

import std/[json, options, sets, tables]

import isonim/core/[computation, owner]

import ../session_vm
import ../collab/[codec, session_core, types]
import synced_signals

type
  Scheduler* = proc(callback: proc())
    ## Runs `callback` once the current turn of the event loop is over.

  SyncPublisher* = ref object
    sessionId*: string
    registry*: SyncRegistry
    collabCore: CollaborativeSessionCore
      ## The session's shared view state (chosen tabs, expanded rows,
      ## watches), sent whole with every snapshot: it is a document, not a
      ## set of signals, and the panes' view signals are projections of it.
    collabPending: bool
      ## The document changed since the last batch, which therefore carries it.
      ##
      ## A MIRROR'S DOCUMENT HAS TO FOLLOW THE PRIMARY'S, not only its view
      ## signals. The mirror projects its own document into its panes on every
      ## view operation it makes (`dispatchLocalViewOp`), and reads it to
      ## remove or reorder a watch (`liveWatchForExpression`). When only a
      ## snapshot carried the document, a mirror whose snapshot left the
      ## primary before the mirror's own operations were applied there kept
      ## that older document for good: the batches set its panes right, and
      ## its next view operation set them back (codetracer-pm issues/
      ## 2026-10-22-a-watch-typed-in-the-browser-never-produces-a-row.md —
      ## under `ct host` the State pane fell back to Locals with no watches).
    revision*: int
      ## The revision of the last batch published (0: none yet).
    publishProc: proc(msg: JsonNode)
    hasReceivers: proc(): bool
      ## Whether a batch cut now would reach anyone. nil: always.
    schedule: Scheduler
    pending: OrderedSet[string]
      ## The keys of the signals that changed since the last batch, in the
      ## order they first changed. ENCODED AT THE FLUSH, not when written:
      ## a signal written several times in one turn is encoded once, and one
      ## written while nobody receives batches is not encoded at all.
    scheduled: bool
    disposeRoot: proc()
    disposed: bool

when defined(js):
  proc queueMicrotask(callback: proc()) {.importjs: "queueMicrotask(#)".}

proc defaultScheduler*(): Scheduler =
  ## The host's own deferral: a microtask on JS, which the platform runs
  ## without being asked. On C there is no mirroring host; the batch is cut
  ## at once.
  when defined(js):
    result = proc(callback: proc()) = queueMicrotask(callback)
  else:
    result = proc(callback: proc()) = callback()

proc flush*(pub: SyncPublisher) =
  ## Publish what changed since the last batch, as one batch. Nothing is sent
  ## when nothing changed.
  ##
  ## WITH NO RECEIVER, NOTHING IS ENCODED OR SENT, and what changed is
  ## dropped: the revision does not move, because no mirror saw a batch, and
  ## a mirror that attaches later is brought up to date by `snapshot`, which
  ## carries every signal as it is then.
  pub.scheduled = false
  if pub.disposed or (pub.pending.len == 0 and not pub.collabPending):
    return
  if not pub.hasReceivers.isNil and not pub.hasReceivers():
    pub.pending.clear()
    pub.collabPending = false
    return
  var batch = newJArray()
  for key in pub.pending:
    let signal = pub.registry.find(key)
    if signal.isSome:
      batch.add %*{"key": key, "value": signal.get.read()}
  pub.pending.clear()
  inc pub.revision
  var msg = %*{"type": "signal-batch", "session": pub.sessionId,
               "revision": pub.revision, "batch": batch}
  if pub.collabPending and not pub.collabCore.isNil:
    msg["collab"] = pub.collabCore.joinSnapshot.toJson
  pub.collabPending = false
  pub.publishProc(msg)

proc snapshot*(pub: SyncPublisher): JsonNode =
  ## Every mirrored signal at the current revision. Pending changes are
  ## published first, so the snapshot's revision is the last batch's and the
  ## next batch follows it.
  pub.flush()
  # Whatever `flush` left (nothing, normally) is in the snapshot: it reads
  # every signal as it is now.
  pub.pending.clear()
  result = %*{"type": "signal-snapshot", "session": pub.sessionId,
              "revision": pub.revision, "batch": pub.registry.snapshot()}
  if not pub.collabCore.isNil:
    result["collab"] = pub.collabCore.joinSnapshot.toJson

proc scheduleFlush(pub: SyncPublisher) =
  ## Cut a batch at the end of this turn, once however many changes ask.
  if not pub.scheduled:
    pub.scheduled = true
    pub.schedule(proc() = pub.flush())

proc observe(pub: SyncPublisher; signal: SyncedSignal) =
  ## One effect per signal. A proc of its own, not a closure built in the
  ## caller's loop: Nim closures created in a loop share the loop's
  ## variables, and every effect would observe the last signal.
  createEffect proc() =
    signal.track()
    pub.pending.incl signal.key
    pub.scheduleFlush()

proc createSyncPublisher*(session: SessionViewModel; sessionId: string;
                          publish: proc(msg: JsonNode);
                          schedule: Scheduler = nil;
                          hasReceivers: proc(): bool = nil): SyncPublisher =
  ## Observe `session`'s mirrored signals and send each batch to `publish`.
  ## `schedule` decides when a batch is cut (`defaultScheduler` when nil).
  ##
  ## The publisher owns its effects in a reactive root of its own, so
  ## `dispose` ends them whatever root the caller is in.
  let pub = SyncPublisher(
    sessionId: sessionId,
    registry: syncedSignalsOf(session),
    collabCore: session.collabCore,
    publishProc: publish,
    hasReceivers: hasReceivers,
    schedule: (if schedule.isNil: defaultScheduler() else: schedule),
    pending: initOrderedSet[string](),
    # Held while the effects take their first reading, so construction
    # schedules no batch.
    scheduled: true)
  createRoot proc(dispose: proc()) =
    pub.disposeRoot = dispose
    for signal in pub.registry.signals:
      pub.observe(signal)
  # Every change to the view document — an operation of this process, or a
  # mirror's applied here — is sent with the next batch. The callback runs
  # once at installation, which, like the effects' first readings, is the
  # snapshot's business and is cleared below.
  if not pub.collabCore.isNil:
    pub.collabCore.addProjectionCallback(proc(state: SharedSessionViewState) =
      if pub.disposed:
        return
      pub.collabPending = true
      pub.scheduleFlush())
  # The effects' first runs recorded every signal's initial value. That is
  # the snapshot's job, not a batch's: a mirror attaches with `snapshot`.
  pub.pending.clear()
  pub.collabPending = false
  pub.scheduled = false
  pub

proc dispose*(pub: SyncPublisher) =
  ## Stop observing. A batch already scheduled sends nothing.
  if pub.isNil or pub.disposed:
    return
  pub.disposed = true
  if not pub.disposeRoot.isNil:
    pub.disposeRoot()
