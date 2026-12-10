## What makes taking a project's writer role atomic: a Web Lock where the host
## has Web Locks, and one in-process mutex where it has not.
##
## ## Why the lock record alone was not enough
##
## `project_store.nim` keeps a lock record per project: the holder and a
## generation. Taking the writer role used to be "read the record; if nobody
## holds it, write one naming this tab". Over a volume that answers later — and
## OPFS always answers later — two tabs that open a project at the same moment
## can both read the record before either has written it. Both then see a free
## project, both write a record, and both believe they are the writer; the
## per-write check stops the one whose record was overwritten only at its first
## write, after its user has been typing into a project it cannot save.
##
## A record read and then written cannot be made atomic by anything the record
## itself holds, so the store now takes the writer role under something that
## IS exclusive:
##
## - **A Web Lock** (https://w3c.github.io/web-locks/), when the host has
##   `navigator.locks`. It is named for the project (`projectLockName`) and
##   requested `exclusive` with `ifAvailable`: the browser grants a lock of one
##   name to one context of the origin at a time, across tabs and workers, so
##   of two tabs that ask at the same moment exactly one is granted it, and the
##   other opens read-only without waiting. The writer keeps the lock for as
##   long as it is the writer. A takeover requests it with `steal`. A tab that
##   is closed, reloaded or crashes loses its locks with its context, so the
##   next tab to ask is granted the lock with no staleness timeout. The seam is
##   `WebLocks`; `host/web_locks.nim` binds it to `navigator.locks`.
## - **One in-process mutex** (`StoreMutex`) otherwise: the in-memory store in a
##   host without Web Locks, or a host-free store used by one process. Every
##   acquisition (the record's read, the decision and the record's write) and
##   every per-write check runs under it, so no acquisition can read the record
##   while another is between its read and its write. It is ONE mutex for the
##   process (`processStoreMutex`) because what it excludes is every other
##   session of the process, and those share nothing else: two sessions over
##   one in-memory volume each build their own `StoreVolume` record.
##
## This module is host-free, like the rest of `platform/`: it reaches no
## browser API, and it composes futures only through `outcome.nim`, so it
## compiles under every `asyncBackend` and keeps an inline answer inline.

import ./outcome

export outcome

const projectLockPrefix* = "noir-studio/project/"
  ## Web Lock names are per origin, so the prefix keeps the store's locks apart
  ## from any other lock a page of the same origin takes.

proc projectLockName*(projectId: string): string =
  ## The name of the Web Lock that a project's writer holds.
  projectLockPrefix & projectId

# ---------------------------------------------------------------------------
# The Web Locks seam
# ---------------------------------------------------------------------------

type
  WebLocks* {.requiresInit.} = ref object
    ## The host's Web Locks, as the store uses them. `host/web_locks.nim`
    ## fills it in from `navigator.locks`; a test fills it in with a fake whose
    ## grants it controls.
    ##
    ## `{.requiresInit.}` for the reason `StoreVolume` carries it: an operation
    ## added here must fail the build at every construction site rather than
    ## default to `nil` in a user's tab.
    available*: bool
      ## False for `noWebLocks`. The store then takes the writer role under
      ## the in-process mutex instead, and never calls the two procs below.
    description*: string
      ## What these locks are, or why there are none. For diagnostics.
    request*: proc(name: string; steal: bool
                  ): PlatformFuture[PlatformOutcome[bool]]
      ## Ask for the exclusive lock `name`, and keep it until `release`.
      ##
      ## With `steal` false this is a request with `ifAvailable`: it answers
      ## `true` when the lock was granted and `false`, at once, when another
      ## context holds it — never by waiting for it. With `steal` true the
      ## lock is taken from whoever holds it and the answer is `true`. A
      ## failure of the request itself is a failed outcome, never `false`:
      ## "another tab is the writer" and "this host could not say" are
      ## different sentences.
    release*: proc(name: string): PlatformFuture[PlatformOutcome[Nothing]]
      ## Give `name` back. Succeeds when this context does not hold it — a
      ## lock that was stolen is already gone — so a caller that is no longer
      ## the writer can always release without first asking whether it still
      ## holds anything.

proc noWebLocks*(why = "this host has no Web Locks"): WebLocks =
  ## The answer for a host without `navigator.locks`. A legitimate value, not a
  ## failure: the store takes the writer role under the in-process mutex.
  WebLocks(
    available: false,
    description: why,
    request: proc(name: string; steal: bool
                 ): PlatformFuture[PlatformOutcome[bool]] =
      resolvedUnsupported[bool]("Web Locks (" & why & ")"),
    release: proc(name: string): PlatformFuture[PlatformOutcome[Nothing]] =
      resolvedUnsupported[Nothing]("Web Locks (" & why & ")"))

# ---------------------------------------------------------------------------
# Running a step once a future has settled, whatever it settled to
# ---------------------------------------------------------------------------

proc tapOutcome[T](future: PlatformFuture[PlatformOutcome[T]];
                   handle: proc(outcome: PlatformOutcome[T])
                  ): PlatformFuture[PlatformOutcome[T]] =
  ## `future`'s own outcome, after `handle` has been given it — exactly once,
  ## for a success, a failed outcome, or a future that failed outright (which
  ## `thenOutcome` reports as a `pkTransport` outcome).
  ##
  ## Built from `thenOutcome` and `recoverOutcome`, never from `onComplete`:
  ## those two run an already-settled future's continuation inline, and
  ## `onComplete` on JS queues it for the next `drainPlatformCallbacks`
  ## instead. Through `onComplete` every acquisition would become a real
  ## promise on JS, even an uncontended one over `memory_volume`.
  var capturedHandle = handle
  recoverOutcome(
    thenOutcome(future, proc(value: T): PlatformFuture[PlatformOutcome[T]] =
      let outcome = succeeded(value)
      capturedHandle(outcome)
      resolved(outcome)),
    proc(error: PlatformError): PlatformFuture[PlatformOutcome[T]] =
      let outcome = failed[T](error)
      capturedHandle(outcome)
      resolved(outcome))

# ---------------------------------------------------------------------------
# The in-process mutex
# ---------------------------------------------------------------------------

type
  StoreMutex* = ref object
    ## A first-come, first-served mutex over futures. Not a thread mutex:
    ## every store runs on its process's one event loop, and what has to be
    ## excluded is another session's future chain, not another thread.
    locked: bool
    waiters: seq[proc()]
      ## Each starts its holder's work, in arrival order. The mutex stays
      ## locked while it is handed from one holder to the next.

proc newStoreMutex*(): StoreMutex =
  StoreMutex(locked: false, waiters: @[])

var theProcessStoreMutex: StoreMutex = nil
  ## The one in-process mutex. Module state rather than a value threaded
  ## through every `openStore`, because its whole purpose is to be the SAME
  ## object for every session of the process; a mutex each caller could
  ## supply would exclude only the sessions that happened to be handed the
  ## same one.

proc processStoreMutex*(): StoreMutex =
  ## The mutex every store without Web Locks takes its writer role under.
  if theProcessStoreMutex.isNil:
    theProcessStoreMutex = newStoreMutex()
  theProcessStoreMutex

proc isLocked*(mutex: StoreMutex): bool =
  ## Whether a holder is running: `serialised` queues behind it when it is.
  mutex.locked

proc waiting*(mutex: StoreMutex): int =
  ## How many holders are queued behind the one that is running.
  mutex.waiters.len

proc handOn(mutex: StoreMutex) =
  ## The running holder is done: start the next one, or unlock.
  if mutex.waiters.len == 0:
    mutex.locked = false
    return
  let next = mutex.waiters[0]
  mutex.waiters.delete(0)
  next()

proc runHolding[T](mutex: StoreMutex;
                   body: proc(): PlatformFuture[PlatformOutcome[T]]
                  ): PlatformFuture[PlatformOutcome[T]] =
  ## Run `body` as the holder, and hand the mutex on once its future settles —
  ## on every path, including `body` raising, because a mutex that one failure
  ## leaves locked would refuse every later acquisition of the process.
  var started: PlatformFuture[PlatformOutcome[T]]
  try:
    started = body()
  except CatchableError as error:
    mutex.handOn()
    return resolvedErr[T](pkFailed, "the store operation failed", error.msg)
  tapOutcome(started, proc(outcome: PlatformOutcome[T]) = mutex.handOn())

proc serialised*[T](mutex: StoreMutex;
                    body: proc(): PlatformFuture[PlatformOutcome[T]]
                   ): PlatformFuture[PlatformOutcome[T]] =
  ## Run `body` when no other holder is running, and answer with its outcome.
  ##
  ## An uncontended call runs `body` at once and returns `body`'s own future,
  ## so over a volume that answers inline the answer is still inline — the
  ## property every store suite relies on to run on the JS backend. A call that
  ## finds the mutex locked returns a future that settles after `body` has run
  ## in its turn.
  ##
  ## `body` must not itself call `serialised` on the same mutex: it would wait
  ## behind itself.
  if not mutex.isLocked:
    mutex.locked = true
    return runHolding(mutex, body)
  var capturedBody = body
  settledLater(proc(settle: proc(value: PlatformOutcome[T])) =
    mutex.waiters.add(proc() =
      discard tapOutcome(runHolding(mutex, capturedBody), settle)))
