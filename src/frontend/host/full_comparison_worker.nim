## host/full_comparison_worker.nim — the scratchpad's "Compare in full"
## (Project-Definitions.md §7.1), run off the interface's thread.
##
## A full comparison runs the project's own code over the WHOLE values, whose
## encodings can be many times the bounded call's, under a work allowance
## scaled to match (`project_executables.scaledWork`). Run where the pane is
## drawn, it would freeze the pane for as long as it takes, so the row could
## neither show that it is running nor take the "Cancel" press it offers.
##
## The work is split where the data is: the job is prepared on the front-end's
## thread, where the samples' values are (`project_definitions_host.
## fullComparisonJob`); this thread runs it (`runFullComparisonJob`, which
## reads nothing but the job) and hands the answer back through a channel the
## host's idle tick drains. One job at a time: the host submits the next once
## the previous answered.
##
## CANCELLING ABANDONS THE RUN. The sandbox's interpreter cannot be stopped
## part-way, so "Cancel" makes the viewmodel forget the request
## (`ScratchpadVM.cancelFullComparison`), whose answer is then dropped when it
## arrives; the run itself ends at its work allowance, which bounds it.

import ./project_definitions_host
import ../../common/value_comparison

type
  FullComparisonAnswer* = object
    request*: int
    expression*: string
    full*: FullComparison

  WorkerMsg = object
    stop: bool
    job: FullComparisonJob

  WorkerChannels = object
    jobs: Channel[WorkerMsg]
    answers: Channel[FullComparisonAnswer]

  FullComparisonWorker* = ref object
    chans: ptr WorkerChannels
    thread: Thread[ptr WorkerChannels]
    running: bool
    inFlight*: int
      ## The request submitted and not answered yet; 0 when none.

proc comparisonLoop(ch: ptr WorkerChannels) {.thread.} =
  while true:
    let msg = ch.jobs.recv()
    if msg.stop: break
    var answer = FullComparisonAnswer(request: msg.job.request,
                                      expression: msg.job.expression)
    {.cast(gcsafe).}:
      answer.full = runFullComparisonJob(msg.job)
    ch.answers.send(answer)

proc startFullComparisonWorker*(): FullComparisonWorker =
  result = FullComparisonWorker(running: true)
  result.chans = cast[ptr WorkerChannels](allocShared0(sizeof(WorkerChannels)))
  result.chans.jobs.open()
  result.chans.answers.open()
  createThread(result.thread, comparisonLoop, result.chans)

proc submit*(w: FullComparisonWorker; job: FullComparisonJob) =
  if w.isNil or not w.running: return
  w.inFlight = job.request
  w.chans.jobs.send(WorkerMsg(job: job))

proc drain*(w: FullComparisonWorker): seq[FullComparisonAnswer] =
  ## Every answer that has arrived, in order. Never blocks.
  if w.isNil or not w.running: return @[]
  while true:
    let (got, answer) = w.chans.answers.tryRecv()
    if not got: break
    if answer.request == w.inFlight:
      w.inFlight = 0
    result.add answer

proc stop*(w: FullComparisonWorker) =
  ## Stop the thread once the run under way ends. Idempotent.
  if w.isNil or not w.running: return
  w.running = false
  w.chans.jobs.send(WorkerMsg(stop: true))
  joinThread(w.thread)
  w.chans.jobs.close()
  w.chans.answers.close()
  deallocShared(w.chans)
