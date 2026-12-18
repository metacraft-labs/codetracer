## viewmodel/host/vcs_gutter_worker.nim — Off-UI-thread Git HEAD-vs-buffer
## hunk diff worker for `VcsGutterService` (CTFEAT-M5 / GS-AREQ1, GS-AREQ2).
##
## Follows the exact non-blocking threading architecture of `vcs_refresh_worker.nim`:
## - Dedicated background thread fed by `Channel[VcsGutterJob]`; results come
##   back over `Channel[VcsGutterResponse]`, optionally waking an event loop
##   via a POSIX pipe fd (`wakeWrite`).
## - Every `git` invocation runs through `native_vcs.runGit` (which always
##   prepends `NoIndexLockGitOptions`, so gutter diffs NEVER take `.git/index.lock`).
## - Latest-wins coalescing: if edits arrive while git is running, only the
##   newest request runs next; stale responses are dropped by `documentVersion`.
## - `stop()` NEVER blocks waiting for a stalled git process.
##
## Native (C) backend only.

when defined(js):
  {.error: "vcs_gutter_worker.nim is native-only".}

import std/[os, strutils]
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
    artificialDelayMs*: int
      ## Optional delay (ms) on the worker thread for latency-budget tests
      ## proving < 2ms p99 UI responsiveness while a 2000ms git call is in flight.

  VcsGutterChannels = object
    jobs: Channel[VcsGutterJob]
    results: Channel[VcsDiffResponse]
    wakeWrite: cint

  VcsGutterWorker* = ref object
    chans: ptr VcsGutterChannels
    thread: Thread[ptr VcsGutterChannels]
    running: bool
    busy: bool
    pending: bool
    pendingJob: VcsGutterJob
    artificialDelayMs*: int
    callbacks: seq[tuple[filePath: string; version: uint64; cb: VcsDiffCallback]]

var detachedGutterWorkers: seq[VcsGutterWorker]
  ## Workers stopped while a slow git call was still executing: retained so the
  ## background thread never touches freed channel memory on completion.

proc computeGitDiffForBuffer*(filePath, currentText: string): VcsDiffResponse =
  ## Run real `git` HEAD blob lookup + pure incremental line diff off-thread.
  ## Never mutates the repo or acquires `.git/index.lock`.
  result = VcsDiffResponse(filePath: filePath, kind: vdrNotTracked)
  if filePath.len == 0:
    return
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
    if curLines.len > 0:
      result.kind = vdrHunks
      result.hunks = @[VcsDiffHunk(
        kind: vlcAdded,
        startLine: 1,
        endLine: curLines.len,
        oldStart: 0,
        oldCount: 0,
        newStart: 1,
        newCount: curLines.len
      )]
    else:
      result.kind = vdrHunks
      result.hunks = @[]
    return

  let baseLines = splitDocumentLines(headBlob.value)
  let curLines = splitDocumentLines(currentText)
  result.kind = vdrHunks
  result.hunks = computeLineDiffHunks(baseLines, curLines)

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
    when defined(posix):
      if ch.wakeWrite >= 0:
        var b = 'g'
        discard posix.write(ch.wakeWrite, addr b, 1)

proc startVcsGutterWorker*(wakeWrite: cint = -1;
                           artificialDelayMs = 0): VcsGutterWorker =
  result = VcsGutterWorker(
    running: true,
    artificialDelayMs: max(0, artificialDelayMs)
  )
  result.chans = cast[ptr VcsGutterChannels](allocShared0(sizeof(VcsGutterChannels)))
  result.chans.jobs.open()
  result.chans.results.open()
  result.chans.wakeWrite = wakeWrite
  createThread(result.thread, workerLoop, result.chans)

proc busy*(w: VcsGutterWorker): bool =
  not w.isNil and (w.busy or w.pending)

proc request*(w: VcsGutterWorker; filePath: string;
              documentVersion: uint64; currentText: string) =
  ## Queue an off-thread git diff. Strictly non-blocking; latest-wins coalescing.
  if w.isNil or not w.running: return
  let job = VcsGutterJob(
    filePath: filePath,
    documentVersion: documentVersion,
    currentText: currentText,
    artificialDelayMs: w.artificialDelayMs
  )
  if w.busy:
    w.pending = true
    w.pendingJob = job
  else:
    w.busy = true
    w.chans.jobs.send(job)

proc take*(w: VcsGutterWorker; resp: var VcsDiffResponse): bool =
  ## Non-blocking poll for finished worker results. Returns the newest finished
  ## response if any arrived since the last call, and starts any coalesced job.
  if w.isNil or not w.running: return false
  while true:
    let (got, r) = w.chans.results.tryRecv()
    if not got: break
    resp = r
    result = true
  if result:
    w.busy = false
    if w.pending:
      w.pending = false
      w.busy = true
      w.chans.jobs.send(w.pendingJob)

proc drainInto*(w: VcsGutterWorker; svc: VcsGutterService): int =
  ## Non-blocking drain of completed worker results straight into `svc`.
  ## Returns the number of responses delivered.
  if w.isNil or not w.running: return 0
  while true:
    let (got, r) = w.chans.results.tryRecv()
    if not got: break
    inc result
    w.busy = false
    if not svc.isNil:
      discard svc.handleResponse(r)
    # Also notify any registered provider callbacks matching this response.
    var kept: seq[tuple[filePath: string; version: uint64; cb: VcsDiffCallback]] = @[]
    for item in w.callbacks:
      if item.filePath == r.filePath and item.version == r.documentVersion:
        if not item.cb.isNil:
          item.cb(r)
      elif item.version > r.documentVersion:
        kept.add item
    w.callbacks = kept
  if result > 0 and not w.busy and w.pending:
    w.pending = false
    w.busy = true
    w.chans.jobs.send(w.pendingJob)

proc makeVcsGutterProvider*(w: VcsGutterWorker): VcsDiffProvider =
  ## Wrap a `VcsGutterWorker` as a non-blocking `VcsDiffProvider` for
  ## `VcsGutterService` / `GutterServicesVM`.
  let worker = w
  result = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
    if worker.isNil or not worker.running: return
    worker.callbacks.add (req.filePath, req.documentVersion, onDone)
    worker.request(req.filePath, req.documentVersion, req.currentText)

proc stop*(w: VcsGutterWorker) =
  ## Stop the worker thread without ever blocking on a slow git subprocess.
  if w.isNil or not w.running: return
  w.running = false
  w.pending = false
  w.callbacks.setLen(0)
  w.chans.jobs.send(VcsGutterJob(stop: true))
  if w.busy:
    detachedGutterWorkers.add w
    return
  joinThread(w.thread)
  w.chans.jobs.close()
  w.chans.results.close()
  deallocShared(w.chans)
