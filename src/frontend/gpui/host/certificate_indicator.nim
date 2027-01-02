## The GPUI status bar's native certificate host.
##
## The facts reader is synchronous, and its ContentOracle closures are lazy:
## moving only the initial read to a worker would still let evaluation run git
## on the UI thread. The worker owns the complete read AND ViewModel evaluation.
## Only the resulting data-only model crosses a channel; no platform, closure,
## future or ViewModel is shared with the window.
##
## On the window's side one read is an IsoNim action (`reads`): its run hands
## the folder to the worker and answers when `poll` receives the reply, so
## whether a read is pending is the action's in-flight state, and "a later
## folder supersedes the one being read" is its coalescing.
import nim_everywhere/async_compat
import isonim/core/owner
import isonim/services/[actions, deferred]
import ../../viewmodel/viewmodels/[certificate_indicator_vm,
                                  certificate_indicator_source]
import ../../viewmodel/host/desktop_native

export certificate_indicator_vm

type
  Request = object
    directory: string
    stop: bool
  Mailbox = object
    requests: Channel[Request]
    replies: Channel[CertificateIndicatorModel]
  NativeCertificateIndicator* = ref object
    model*: CertificateIndicatorModel
    mailbox: ptr Mailbox
    worker: Thread[ptr Mailbox]
    directory: string
      ## The folder asked about last: the only one whose answer is shown.
    reads: Action[string, CertificateIndicatorModel]
      ## One read of a folder's facts on the worker, until its reply.
    answer: Deferred[CertificateIndicatorModel]
      ## The running read's answer, settled by `poll` when the worker replies.
    endReads: proc()
      ## Ends the reactive root `reads` lives in.

proc failedModel(message: string): CertificateIndicatorModel =
  ## A failed computation is an honest complete answer, never a pending
  ## partial snapshot or a permanent "not looked yet".
  result = newCertificateIndicatorVm(nil).model
  result.state = cisUnverifiable
  result.label = UnverifiableLabel
  result.summary = "The certificate facts could not be read: " & message
  result.remedy = FixConfigurationRemedy

proc workerMain(mailbox: ptr Mailbox) {.thread.} =
  # The native facade's closure types are not annotated gcsafe. Every object
  # reachable here is constructed on this thread and stays here; channels
  # copy only request strings and the model's strings/sequences/enums.
  # awaitSync drains asyncdispatch's thread-local dispatcher, never the UI's.
  {.cast(gcsafe).}:
    while true:
      let request = mailbox.requests.recv()
      if request.stop:
        return
      var model: CertificateIndicatorModel
      try:
        let vm = newCertificateIndicatorVm(platformCertificateFactsReader(
          newDesktopNativePlatform(), request.directory,
          standardPlatformTriple(hostOS, hostCPU)))
        discard vm.refresh(citStartup)
        model = vm.model
      except CatchableError as err:
        model = failedModel(err.msg)
      mailbox.replies.send(model)

proc newNativeCertificateIndicator*(): NativeCertificateIndicator =
  ## Own one worker for this window, stopped by close after its loop ends.
  let self = NativeCertificateIndicator(
    model: newCertificateIndicatorVm(nil).model)
  self.mailbox = cast[ptr Mailbox](allocShared0(sizeof(Mailbox)))
  self.mailbox.requests.open()
  self.mailbox.replies.open()
  try:
    createThread(self.worker, workerMain, self.mailbox)
  except CatchableError as err:
    self.mailbox.requests.close()
    self.mailbox.replies.close()
    deallocShared(self.mailbox)
    self.mailbox = nil
    self.model = failedModel(err.msg)
  createRoot proc(dispose: proc()) =
    self.endReads = dispose
    # COALESCED: at most one read runs and one waits, with the folder asked
    # about last, so navigation cannot queue reads without bound. A folder
    # asked about while a read runs is read when it ends; one asked about
    # after it replaces it.
    self.reads = createAction(
      proc(directory: string): PlatformFuture[CertificateIndicatorModel] =
        self.answer = newDeferred[CertificateIndicatorModel]("certificate facts")
        self.mailbox.requests.send(Request(directory: directory))
        self.answer.future,
      whenBusy = WhenBusy.coalesce,
      onSettled = proc(directory: string;
                       outcome: Outcome[CertificateIndicatorModel]) =
        # A superseded folder's answer is dropped before any model field
        # changes: the footer never shows a folder it has left, even once.
        if directory != self.directory:
          return
        case outcome.kind
        of OutcomeKind.answered: self.model = outcome.value
        of OutcomeKind.failed: self.model = failedModel(outcome.error)
        of OutcomeKind.refused, OutcomeKind.interrupted: discard)
  self

proc request*(self: NativeCertificateIndicator; directory: string) =
  ## Called by the footer's draw: reusing a folder does no work. A changed
  ## folder supersedes the in-flight result.
  if self.isNil or self.mailbox.isNil or self.directory == directory or
     directory.len == 0:
    return
  self.directory = directory
  discard self.reads.call(directory)

proc pending*(self: NativeCertificateIndicator): bool =
  not self.isNil and not self.mailbox.isNil and self.reads.inFlight

proc poll*(self: NativeCertificateIndicator): bool =
  ## On the UI thread: hand the worker's reply, if one came, to the running
  ## read, and report whether one did. The read settles, and `model`
  ## changes, when the platform's callbacks next run
  ## (`drainPlatformCallbacks`), which is the caller's to drive, on the
  ## window's tick: never here, because the footer's draw calls this too,
  ## and running every ready callback of the application in the middle of a
  ## draw would run their work there.
  if not self.pending:
    return false
  let (received, model) = self.mailbox.replies.tryRecv()
  if not received:
    return false
  self.answer.resolve(model)
  true

proc close*(self: NativeCertificateIndicator) =
  ## Once the window loop has ended, let the active read finish and join
  ## before freeing its channels. No worker can retain the window or redraw
  ## it after close, and closing twice is harmless.
  if self.isNil:
    return
  if not self.mailbox.isNil:
    self.mailbox.requests.send(Request(stop: true))
    joinThread(self.worker)
    self.mailbox.requests.close()
    self.mailbox.replies.close()
    deallocShared(self.mailbox)
    self.mailbox = nil
  # A read the worker answered after its last poll is dropped with the
  # channel, and ending the action silences it. The action ends here also
  # when no worker ever started (`createThread` failed).
  if not self.endReads.isNil:
    let endReads = self.endReads
    self.endReads = nil
    endReads()
