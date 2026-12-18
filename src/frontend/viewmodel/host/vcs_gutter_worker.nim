## viewmodel/host/vcs_gutter_worker.nim — Off-UI-thread Git HEAD-vs-buffer
## hunk diff worker for `VcsGutterService` (CTFEAT-M5 / GS-AREQ1, GS-AREQ2).
##
## Follows the non-blocking threading architecture of `vcs_refresh_worker.nim`:
## - Dedicated background thread fed by `Channel[VcsGutterJob]`; results come
##   back over `Channel[VcsDiffResponse]`, optionally waking an event loop
##   via a POSIX pipe fd (`wakeWrite`).
## - Every `git` invocation runs through `native_vcs.runGit` (which always
##   prepends `NoIndexLockGitOptions`, so gutter diffs NEVER take
##   `.git/index.lock` and never run a repository's `core.fsmonitor` hook).
## - One job on the thread at a time; the jobs waiting behind it are kept
##   latest-wins PER FILE, and a document on screen (`VcsDiffRequest.visible`)
##   goes before one that is not — with several editors open, the one being
##   looked at is diffed first.
## - Each answer reaches the service exactly once: through the callback the
##   provider registered (`makeVcsGutterProvider`), or, for a direct
##   `request`, through `drainInto`'s service.
## - `stop()` NEVER blocks waiting for a stalled git process. A worker stopped
##   mid-call is parked and reclaimed (thread joined, channels freed) the next
##   time any worker starts or stops after its thread has finished; it never
##   writes to the wake fd after `stop` returns.
##
## Native (C) backend only.

when defined(js):
  {.error: "vcs_gutter_worker.nim is native-only".}

import std/[atomics, os, strutils]
when defined(posix):
  import std/posix

import ./native_vcs
import ../viewmodels/vcs_gutter_service

type
  VcsGutterJob* = object
    stop*: bool
    filePath*: string
    documentVersion*: uint64
    currentText*: string
    visible*: bool
      ## The document is on screen: served before documents that are not.
    artificialDelayMs*: int
      ## Optional delay (ms) on the worker thread for latency-budget tests
      ## proving < 2ms p99 UI responsiveness while a 2000ms git call is in flight.

  VcsGutterChannels = object
    jobs: Channel[VcsGutterJob]
    results: Channel[VcsDiffResponse]
    wakeWrite: Atomic[cint]
      ## -1 once the owner stopped the worker: the thread never writes to an
      ## fd the owner may have closed (and the OS reused) after `stop`.
    finished: Atomic[bool]
      ## The thread has left its loop: it may be joined without blocking.

  PendingCallback = tuple[filePath: string; version: uint64; cb: VcsDiffCallback]

  VcsGutterWorker* = ref object
    chans: ptr VcsGutterChannels
    thread: Thread[ptr VcsGutterChannels]
    running: bool
    busy: bool
    queue: seq[VcsGutterJob]
      ## Jobs waiting for the thread: at most one per file (latest wins).
    artificialDelayMs*: int
    callbacks: seq[PendingCallback]
    jobsRun*: int
      ## Jobs handed to the thread (headless verification of coalescing).

var detachedGutterWorkers: seq[VcsGutterWorker]
  ## Workers stopped while a slow git call was still executing: retained so the
  ## background thread never touches freed channel memory on completion, and
  ## reclaimed by `reapDetachedGutterWorkers` once their thread has finished.

proc computeGitDiffForBuffer*(filePath, currentText: string): VcsDiffResponse =
  ## Run real `git` HEAD blob lookup + pure incremental line diff off-thread.
  ## Never mutates the repo or acquires `.git/index.lock`.
  result = VcsDiffResponse(filePath: filePath, kind: vdrNotTracked)
  if filePath.len == 0:
    return
  # `expandFilename` resolves symlinks (realpath), as `--show-toplevel` does,
  # so a file under a symlinked directory still gets a path inside the repo.
  let absPath = expandFilename(filePath)
  let dir = parentDir(absPath)
  if dir.len == 0 or not dirExists(dir):
    return

  let top = runGit(dir, @["rev-parse", "--show-toplevel"])
  if not top.ok:
    # Outside any git repository: clean empty gutter, not an error.
    result.kind = vdrNotTracked
    return
  let repoRoot = top.value.strip()
  if repoRoot.len == 0:
    result.kind = vdrNotTracked
    return

  var relPath = relativePath(absPath, repoRoot).replace('\\', '/')
  if relPath.startsWith("../") or relPath == "..":
    result.kind = vdrNotTracked
    return

  let headBlob = runGit(repoRoot, @["show", "HEAD:" & relPath])
  if not headBlob.ok:
    # Check whether file is tracked in HEAD vs newly added / untracked / unborn HEAD.
    let lsRes = runGit(repoRoot, @["ls-files", "--error-unmatch", "--", relPath])
    if not lsRes.ok:
      result.kind = vdrNotTracked
      return
    # Tracked in index (staged new file) with no HEAD commit yet: all lines added.
    let curLines = splitDocumentLines(currentText)
    result.kind = vdrHunks
    if curLines.len > 0:
      result.hunks = @[VcsDiffHunk(
        kind: vlcAdded,
        startLine: 1,
        endLine: curLines.len,
        oldStart: 0,
        oldCount: 0,
        newStart: 1,
        newCount: curLines.len
      )]
    return

  let baseLines = splitDocumentLines(headBlob.value)
  let curLines = splitDocumentLines(currentText)
  result.kind = vdrHunks
  result.hunks = computeLineDiffHunks(baseLines, curLines)

proc wake(ch: ptr VcsGutterChannels) =
  when defined(posix):
    let fd = ch.wakeWrite.load()
    if fd >= 0:
      var b = 'g'
      discard posix.write(fd, addr b, 1)

proc workerLoop(ch: ptr VcsGutterChannels) {.thread.} =
  while true:
    let job = ch.jobs.recv()
    if job.stop:
      break
    if job.artificialDelayMs > 0:
      sleep(job.artificialDelayMs)
    var resp: VcsDiffResponse
    {.cast(gcsafe).}:
      try:
        resp = computeGitDiffForBuffer(job.filePath, job.currentText)
        resp.documentVersion = job.documentVersion
      except CatchableError as err:
        resp = VcsDiffResponse(
          filePath: job.filePath,
          documentVersion: job.documentVersion,
          kind: vdrError,
          errorMessage: err.msg
        )
    ch.results.send(resp)
    ch.wake()
  ch.finished.store(true)

proc freeChannels(w: VcsGutterWorker) =
  w.chans.jobs.close()
  w.chans.results.close()
  deallocShared(w.chans)
  w.chans = nil

proc reapDetachedGutterWorkers*(): int =
  ## Join and free every parked worker whose thread has finished. Never
  ## blocks. Answers how many were reclaimed.
  var kept: seq[VcsGutterWorker] = @[]
  for w in detachedGutterWorkers:
    if not w.chans.isNil and w.chans.finished.load():
      joinThread(w.thread)
      w.freeChannels()
      inc result
    else:
      kept.add w
  detachedGutterWorkers = kept

proc detachedGutterWorkerCount*(): int = detachedGutterWorkers.len

proc startVcsGutterWorker*(wakeWrite: cint = -1;
                           artificialDelayMs = 0): VcsGutterWorker =
  discard reapDetachedGutterWorkers()
  result = VcsGutterWorker(
    running: true,
    artificialDelayMs: max(0, artificialDelayMs)
  )
  result.chans = cast[ptr VcsGutterChannels](allocShared0(sizeof(VcsGutterChannels)))
  result.chans.jobs.open()
  result.chans.results.open()
  result.chans.wakeWrite.store(wakeWrite)
  result.chans.finished.store(false)
  createThread(result.thread, workerLoop, result.chans)

proc busy*(w: VcsGutterWorker): bool =
  not w.isNil and (w.busy or w.queue.len > 0)

proc startNext(w: VcsGutterWorker) =
  ## Hand the thread the next job: a visible document's first, else the
  ## oldest waiting.
  if w.busy or w.queue.len == 0: return
  var pick = 0
  for i, j in w.queue:
    if j.visible:
      pick = i
      break
  let job = w.queue[pick]
  w.queue.delete(pick)
  w.busy = true
  inc w.jobsRun
  w.chans.jobs.send(job)

proc request*(w: VcsGutterWorker; filePath: string;
              documentVersion: uint64; currentText: string;
              visible = true) =
  ## Queue an off-thread git diff. Strictly non-blocking; a job still waiting
  ## for the same file is replaced (latest wins).
  if w.isNil or not w.running: return
  let job = VcsGutterJob(
    filePath: filePath,
    documentVersion: documentVersion,
    currentText: currentText,
    visible: visible,
    artificialDelayMs: w.artificialDelayMs
  )
  var replaced = false
  for q in w.queue.mitems:
    if q.filePath == filePath:
      q = job
      replaced = true
      break
  if not replaced:
    w.queue.add job
  w.startNext()

proc deliver(w: VcsGutterWorker; r: VcsDiffResponse;
             svc: VcsGutterService): bool =
  ## Hand `r` to the callbacks registered for it, or to `svc` when none was.
  ## Callbacks for older versions of the same file can never be answered
  ## (their jobs were superseded) and are dropped.
  var matched = false
  var kept: seq[PendingCallback] = @[]
  var due: seq[VcsDiffCallback] = @[]
  for item in w.callbacks:
    if item.filePath == r.filePath and item.version == r.documentVersion:
      matched = true
      if not item.cb.isNil: due.add item.cb
    elif item.filePath == r.filePath and item.version < r.documentVersion:
      discard
    else:
      kept.add item
  w.callbacks = kept
  for cb in due:
    cb(r)
  if not matched and not svc.isNil and r.filePath == svc.filePath:
    discard svc.handleResponse(r)
    matched = true
  matched

proc take*(w: VcsGutterWorker; resp: var VcsDiffResponse): bool =
  ## Non-blocking poll for a finished result, WITHOUT delivering it anywhere.
  ## Starts the next waiting job.
  if w.isNil or not w.running: return false
  let (got, r) = w.chans.results.tryRecv()
  if not got: return false
  resp = r
  w.busy = false
  w.startNext()
  true

proc drain*(w: VcsGutterWorker; svc: VcsGutterService = nil): int =
  ## Non-blocking: deliver every finished result (see `deliver`) and keep the
  ## thread fed. Returns the number of results delivered.
  if w.isNil or not w.running: return 0
  while true:
    let (got, r) = w.chans.results.tryRecv()
    if not got: break
    inc result
    w.busy = false
    discard w.deliver(r, svc)
    w.startNext()
  w.startNext()

proc drainInto*(w: VcsGutterWorker; svc: VcsGutterService): int =
  ## `drain`, delivering results nobody registered a callback for to `svc`.
  w.drain(svc)

proc makeVcsGutterProvider*(w: VcsGutterWorker): VcsDiffProvider =
  ## Wrap a `VcsGutterWorker` as a non-blocking `VcsDiffProvider` for
  ## `VcsGutterService` / `GutterServicesVM`. Answers arrive through `drain`.
  let worker = w
  result = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
    if worker.isNil or not worker.running: return
    worker.callbacks.add (req.filePath, req.documentVersion, onDone)
    worker.request(req.filePath, req.documentVersion, req.currentText,
                   visible = req.visible)

proc stop*(w: VcsGutterWorker) =
  ## Stop the worker thread without ever blocking on a slow git subprocess.
  if w.isNil or not w.running: return
  w.running = false
  w.queue.setLen(0)
  w.callbacks.setLen(0)
  # No wake-ups after this returns: the owner may close the fd next.
  w.chans.wakeWrite.store(-1)
  w.chans.jobs.send(VcsGutterJob(stop: true))
  if w.busy and not w.chans.finished.load():
    detachedGutterWorkers.add w
  else:
    joinThread(w.thread)
    w.freeChannels()
  discard reapDetachedGutterWorkers()
