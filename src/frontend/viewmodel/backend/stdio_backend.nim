## backend/stdio_backend.nim
##
## DapStdioBackend — native-only BackendService that speaks DAP protocol
## over stdin/stdout pipes to a replay-server child process.
##
## This module spawns ``replay-server dap-server --stdio`` and communicates
## using the standard DAP wire format:
##
##   Content-Length: <N>\r\n
##   \r\n
##   <N bytes of JSON>
##
## The implementation uses **synchronous blocking I/O** — there are no
## async loops. An owned worker independently drains stderr; it never reads
## or writes DAP. This is intentional: the primary
## use-case is sequential integration tests where simplicity trumps
## concurrency.  Each ``sendDapRequest`` call blocks until the matching
## response arrives, buffering any interleaved events for later retrieval.
##
## Compile with ``nim c`` (native backend only — uses std/osproc).
##
## ## CTUI-14: THE READS ARE BOUNDABLE, AND BY DEFAULT THEY ARE NOT BOUND
##
## Until CTUI-14 every read here was a blocking read with a message budget and
## no clock, and that is a defect a terminal front-end cannot survive.  CTUI-11
## measured the first half of it and closed it: ``replay-server`` exits 2 and
## writes no DAP at all for a folder it cannot open, so
## ``src/frontend/host/native_host.traceFolderProblem`` now ``stat``s for
## the three trace shapes BEFORE the tty is claimed.  CTUI-14 measured the other
## half, on a folder that passes every one of those ``stat``s:
##
##   $ head -c 4096 /dev/urandom > wedge/trace.bin
##   $ codetracer-tui wedge
##
## ``replay-server`` answers ``initialize``, ``configurationDone`` and
## ``launch`` **in full** (``Content-Length: 102``, all 102 bytes,
## ``success: true``) and then **never sends the ``stopped`` event the handshake
## is waiting for, and never exits**.  The old ``readDapMessage`` blocked inside
## the header read for ever, behind an alternate screen the driver had already
## claimed, with ``ISIG`` cleared by ``cfmakeraw`` and no input loop yet running
## — so ``Ctrl+c`` did nothing and the user's only recovery was a kill from
## another terminal.  Reproduced, and the reproduction is
## ``src/frontend/tui/tests/real_terminal/test_real_pty_lifecycle.nim``.
##
## Note where that stall lands: at a MESSAGE BOUNDARY.  ``broken`` below is the
## guard for the other case — a stall part way through a body — which is
## reachable and is not what this folder produces.
##
## ``DapReadBound`` is the fix, and it has two independent halves because
## neither alone closes the hole:
##
##   * a **real clock** (``timeoutMs``), so an UNATTENDED session — a CI job, a
##     pane nobody is watching — eventually fails by name instead of hanging;
##   * an **escape hatch** (``interruptFd`` + ``onInterrupt``), so an ATTENDED
##     one does not have to wait out the clock.  The fd is selected on beside
##     the child's pipe, so the user's keystroke wakes the same ``select`` the
##     engine's answer would have.
##
## **The default is ``DapReadBound()``: ``timeoutMs = 0``, ``interruptFd = -1``,
## no callback — which is byte-for-byte the behaviour every caller had before.**
## That is deliberate.  Twenty-five suites share this module and their reads are
## the same blocking reads they always were; the front-end that owns a terminal
## is the caller that asks for a bound, because it is the caller that has
## something to lose.
##
## The clock tells a STOPPED peer from a working one, and some operations are
## silent BY DESIGN for as long as they work: a step or ``continue`` is
## answered only once the move lands, and a tracepoint sweep sends nothing
## until the whole recording is swept. ``DapReadBound.untimedOperations`` lets
## an attended front-end exempt exactly those reads (``SilentOperationCommands``
## and ``waitForEvent(operation = true)``) while keeping the clock on every
## ordinary request; where such a read is timed and runs out, the channel is
## declared dead, so the operation's late answer is never read as a later
## request's (codetracer-pm ``spec/CLI/ct/ui-selection.md`` §8b).
##
## ## WHY THIS MODULE READS THE FILE DESCRIPTOR AND NOT ``outputStream``
##
## **``osproc.outputStream`` is BUFFERED on POSIX**, and that fact is what makes
## the obvious implementation of the bound silently wrong.  ``osproc``'s POSIX
## branch builds it with ``createStream(p.outHandle, fmRead)``, which is
## ``open(f, handle, fmRead)`` followed by ``newFileStream(f)`` — a C ``FILE*``
## with ordinary stdio buffering (``nim/lib/pure/osproc.nim:1435-1451``).  Ask it
## for 295 bytes and ``fread`` pulls a whole ``BUFSIZ`` off the pipe and hands
## back the 295; the rest sits in a userspace buffer that ``select`` cannot see
## and ``FIONREAD`` reports as zero.
##
## The first version of this change put a ``select`` in front of the same stream
## reads and it wedged the ordinary case: after the ``initialize`` response the
## kernel pipe was genuinely empty, the ``initialized`` event was already in the
## ``FILE*``, and the clock expired against a peer that had answered.  MEASURED
## rather than reasoned about — ``ioctl(FIONREAD)`` returned 0 on the pipe while
## a blocking read on the same descriptor returned instantly.  (The unbuffered
## ``FileHandleStream`` in ``nim/lib/pure/streams.nim`` is real, and it is the
## **Windows** branch of ``osproc``; reading the wrong ``when`` arm is how the
## first version came to be written.)
##
## So the reads below own their buffer: one ``posix.read`` on
## ``process.outputHandle`` into ``readBuf``, and every header byte and body
## byte served out of it.  ``select`` is then exact, because the only place a
## byte can be hiding is a buffer this module can look in.  ``outputStream`` is
## never touched for reading, which is what keeps the two buffers from becoming
## two.
##
## The change is invisible to the twenty-five suites that share this module,
## with one exception that is a fix rather than a difference: the body read is
## now a LOOP.  A pipe hands over at most one buffer at a time, so a DAP message
## larger than the pipe's capacity used to arrive short at the single
## ``readData`` and be reported as a malformed message.
##
## Reference:
##   DAP wire format: https://microsoft.github.io/debug-adapter-protocol/overview#base-protocol

when defined(js):
  {.error: "stdio_backend.nim is native-only (requires std/osproc)".}

import std/[json, monotimes, osproc, streams, strutils, os, tables, times,
            asyncdispatch]
when defined(posix):
  import std/posix
import backend_service
import dap_errors
import stderr_capture
import engine_stall_dump

export dap_errors

type
  DapReadBound* = object
    ## What ends a read that the peer is not answering.
    ##
    ## A VALUE, so a caller states its whole policy in one place and a test can
    ## assert on it without a process.  The zero value is "no bound at all",
    ## which is what every caller had before CTUI-14 and what every caller that
    ## does not own a terminal still has.
    timeoutMs*: int
      ## How long a single message may take to arrive, in milliseconds.
      ## ``0`` means unbounded.
      ##
      ## PER MESSAGE AND NOT PER SESSION.  A step through a long recording is
      ## allowed to take as long as it takes; what this catches is a peer that
      ## has stopped answering entirely, which is a different fact from a peer
      ## that is slow.
    interruptFd*: cint
      ## A file descriptor watched alongside the child's pipe.  ``-1`` for
      ## none.  In the TUI it is ``STDIN_FILENO``: the terminal is already in
      ## raw mode when the handshake runs, so the user's ``Ctrl+c`` arrives
      ## here as a readable byte rather than as a signal.
    onInterrupt*: proc(): bool {.closure.}
      ## Called when ``interruptFd`` becomes readable.  ``true`` abandons the
      ## read with ``DapInterruptedError``; ``false`` means "that byte was not
      ## an abort, keep waiting".
      ##
      ## THE CALLBACK CONSUMES THE BYTE.  This module must not: it does not
      ## know what an input token is, and a front-end that had its keystroke
      ## eaten by its debug adapter would be a worse defect than the one this
      ## exists to fix.
    progressCapMs*: int
      ## A read whose ``timeoutMs`` ran out while the engine kept WRITING
      ## TO STDERR is not a stall: the replay server's workers log as they
      ## go (an rr replay's spawn, its socket, its run to the entry), and a
      ## recording that takes longer than the budget to open on a loaded
      ## host is still opening. With this set (``> 0``) the budget measures
      ## silence on stdout AND stderr together, and a read gives up only
      ## after ``timeoutMs`` with neither, or after ``progressCapMs`` in all.
      ## ``0`` (the default) keeps the plain per-message budget.
      ##
      ## Measured 2026-11-26: opening a native rr recording through the pane
      ## server took 32.6 s once on a loaded host, its worker logging all the
      ## while, and was refused at the 30 s budget; the same open took 5.9 s
      ## and 9.9 s on the next runs.
    onWait*: proc() {.closure.}
      ## Called while a bounded read waits with nothing arriving, about every
      ## ``InterruptPollMs``: the waiting host's chance to keep its screen
      ## alive — a resize, an elapsed-time note — while the engine works. It
      ## must not read the engine's channel (this read owns it) and must not
      ## consume the interrupt fd (``onInterrupt`` does). Nil: none.
    untimedOperations*: bool
      ## Whether a read that waits for an engine OPERATION is exempt from
      ## ``timeoutMs``.  ``false`` (the default, and every caller before the
      ## sweep-stall issue) times every read alike.
      ##
      ## AN OPERATION IS SILENT BY DESIGN until it has finished traversing the
      ## recording: a step or ``continue`` (``SilentOperationCommands``) is
      ## answered only once the move has landed, and ``ct/run-tracepoints``
      ## sends nothing at all until the whole recording is swept.  Over a large
      ## recording either can be silent for longer than any budget short enough
      ## to be useful, and a peer that is working is a SLOW peer, not a stopped
      ## one — the distinction ``timeoutMs`` exists to draw.  So a front-end
      ## somebody is watching sets this, and keeps the clock on every ordinary
      ## request; an engine that exits still ends the wait (end of stream).
      ## The interrupt half, if armed, still applies to these reads.
      ##
      ## A run nobody watches leaves it ``false``: there, a silent operation is
      ## a stall like any other, and ``readDapMessage`` then declares the
      ## channel dead (``abandonedOperation``), because the operation's answer
      ## will still arrive at a point nobody can know.
      ##
      ## Contract: codetracer-pm ``spec/CLI/ct/ui-selection.md`` §8b.

  DapRequestRefusedError* = object of CatchableError
    ## The peer ANSWERED a request whose answer the caller was synchronising
    ## on through an event, and the answer was ``success: false``.  ``msg`` is
    ## the engine's ``message``, verbatim (``requestRefusalText``).
    ##
    ## A DISTINCT TYPE, for the reason ``DapStalledError`` is one: "the engine
    ## refused this", "the engine went quiet" and "the engine refused the whole
    ## recording" (``DapLaunchRefusedError``) are different reports, and a
    ## refusal is the one after which the session is still good — the engine
    ## stopped working on THIS request and is serving the next one.
    ##
    ## It exists because a refusal can be the ONLY answer.  A request sent
    ## with ``sendDapRequestNoResponse`` whose result is an event —
    ## ``ct/run-tracepoints``, answered by ``ct/tracepoint-results`` — is
    ## refused by a response and no event: ``Handler::run_tracepoints``
    ## (``src/db-backend/src/dap_handler.rs``) returns at the first ``?`` in
    ## ``handle_trace_steps`` before the event is sent, and ``dap_server.rs``'s
    ## ``send_failed_response`` answers the request ``success: false`` with the
    ## error's text.  A wait for the event alone then has nothing to end it,
    ## and in an attended terminal — no clock on an operation, no interrupt —
    ## that froze the screen for good (codetracer#880).  ``waitForEvent``'s
    ## ``answerOf`` ends the wait on that response and raises this.

  DapLaunchRefusedError* = object of CatchableError
    ## The peer ANSWERED, and what it answered was that the trace it had
    ## already acknowledged cannot be opened.  ``msg`` is the engine's own
    ## sentence, verbatim.
    ##
    ## THE FOURTH STATE, and the one this file was missing.  Taking the three
    ## that were already here as given — the adapter died, the adapter refused
    ## a *request*, the adapter went quiet — a refusal of the whole recording
    ## arrives as none of them.  ``replay-server`` answers ``launch``
    ## ``success: true`` before it opens anything, so a load it cannot perform
    ## can only be reported out of band, as a ``ct/notification`` of kind
    ## ``Error``.  ``waitForEvent`` buffered that notification like any other
    ## event and kept reading, so the wait for ``stopped`` ended on
    ## ``bound.timeoutMs`` and was reported as ``DapStalledError`` — a peer
    ## that had stated its reason, reported as a peer that had gone silent.
    ##
    ## Distinct from ``DapStalledError`` because the remedies are opposite: a
    ## stalled engine is worth retrying and worth investigating, and a stated
    ## refusal is neither — it will say the same thing every time, and what it
    ## says is what the user needs.

  PendingAnswer = object
    ## A deferred request in flight: its future (nil for a synchronous
    ## caller that was answered `prefetched` at once), and, when it was sent
    ## while prefetching, the key its answer is kept under.
    future: Future[JsonNode]
    key: string
    forStop: bool

  DapStdioBackend* = ref object
    ## Manages a replay-server child process and provides synchronous
    ## DAP request/response communication over pipes.
    process*: Process
      ## The replay-server child process.
    stderrCapture: StderrCapture
    closedDiagnostics: string
      ## A bounded stderr tail retained even after close releases the pipe.
    seqCounter: int
      ## Monotonically increasing sequence number for outgoing requests.
    routingThreadId*: int
      ## M42 §14.8: the composed thread id of the recording this session's
      ## requests go to, stamped on every request's `threadId` by the two
      ## send primitives below (`routedArgs`); `0`, the default, sends every
      ## request as it was given. Set through
      ## `BackendService.setRoutingThreadId` when the user switches process.
    closed: bool
      ## `close` has run: a second call (a host that closes the session it
      ## also handed to an SDK that disconnects it) does nothing.
    refusal*: string
      ## The engine's own sentence when this channel stands for a recording it
      ## refused (`newRefusedBackend`): there was never a child to talk to.
      ## Empty on every channel that has one.
    eventQueue*: seq[JsonNode]
      ## Buffer of DAP events received while waiting for a response.
      ## Tests can inspect or drain this queue after each action.
    undelivered*: seq[JsonNode]
      ## Every event read off the stream that has not yet been handed to the
      ## `BackendService` subscribers `toBackendService` collects.
      ##
      ## SEPARATE FROM `eventQueue`, because the two have different owners:
      ## `eventQueue` is the synchronous caller's (`waitForEvent` consumes
      ## from it, `drainEvents` empties it), and a subscriber must see an event
      ## whether or not a synchronous caller has already drained it.
      ##
      ## Until 2026-09-23 the adapter collected subscribers and never called
      ## one, so on every native host `FlowVM`'s `ct/updated-flow` handler —
      ## the only path the flow window arrives by — was dead, and the flow
      ## overlay had nothing to draw.
    eventHandlers: seq[EventHandler]
      ## Subscribers belong to the transport so a host that reads the raw
      ## channel can explicitly deliver pending events without another RPC.
    deliveringEvents: bool
    bound*: DapReadBound
      ## CTUI-14.  Unbounded by default; see this module's header.
    stalled: bool
      ## Set when a read ran out ``bound.timeoutMs`` with nothing arriving: the
      ## engine has already been given its whole budget to answer and did not.
      ##
      ## `close` reads it. An engine that stopped answering is not asked to
      ## shut down gracefully as well — the same three-second wait for it to
      ## notice its stdin closing would follow a budget it has just spent,
      ## and an engine wedged INSIDE an operation (blocked opening a container
      ## that never yields a byte, measured 2026-10-30) never notices: the
      ## terminal's stalled open then ended at budget + 3 s instead of on its
      ## clock. A user interrupt does not set this — that engine may be
      ## perfectly healthy, and keeps its graceful exit.
    broken: bool
      ## Set when a read was abandoned PART WAY THROUGH A MESSAGE.
      ##
      ## A `DapStalledError` or a `DapInterruptedError` can arrive after the
      ## header has been consumed and before the body has — an adapter that
      ## announces N bytes and sends fewer, or a user who interrupts between
      ## the two — so the stream is left at an offset that is not a message
      ## boundary. Every later read would then parse a message's tail as a
      ## header and report something that is true of nothing.
      ##
      ## THE WEDGE IN THIS MODULE'S HEADER DOES NOT DO THIS. That folder
      ## stalls at a message BOUNDARY (`launch` is answered in full and
      ## `stopped` never arrives), so `consumed` is false there and this flag
      ## stays clear. The guard is here because the interrupt half makes
      ## mid-message abandonment reachable, not because the reproduction
      ## demonstrates it.
      ##
      ## So the channel is declared dead instead. That is not a limitation of
      ## the mechanism, it is what abandoning a framed protocol MEANS, and the
      ## alternative — carrying on and reporting nonsense — is how a hang
      ## becomes a wrong answer. `main.nim` installs the interrupt half of the
      ## bound only for the handshake for this reason: there, the next thing
      ## that happens is that the session is thrown away.
    abandonedOperation: bool
      ## Set when an OPERATION read (``readDapMessage(operation = true)``) was
      ## given up: it ran out of ``bound.timeoutMs``, or the interrupt half
      ## abandoned it.
      ##
      ## Unlike a response, which ``sendDapRequest`` matches by
      ## ``request_seq`` and so can never mistake for another's, an
      ## operation's answer is a set of EVENTS — ``stopped`` and
      ## ``ct/complete-move``, or a sweep's ``ct/tracepoint-results`` — that
      ## the engine still sends once it finishes, at a point nobody can know.
      ## Read later, they would be taken as the answer to whatever was asked
      ## next: the previous sweep's hits returned for a new one, or a
      ## ``continue``'s landing reported as the next step's.  So the channel
      ## is declared dead instead, and every later read fails at once.  Only a
      ## run with the clock on these reads (``untimedOperations`` false: one
      ## nobody watches) can reach it, and such a run ends on the stall.
    deferMoves*: bool
      ## Whether a MOVE sent through the `BackendService` adapter
      ## (`DeferredMoveCommands`) is sent and LEFT IN FLIGHT instead of read to
      ## its answer: `send` returns a pending future at once and the host
      ## completes it when the answer arrives (`pollMove`, `takeLandedMove`).
      ## False (the default, and every host but the terminal's input loop)
      ## keeps every send synchronous.
      ##
      ## A move is silent until it lands — over a long recording for seconds —
      ## and a host whose input loop is single-threaded is frozen for all of
      ## it when the read blocks: no key, no repaint, no plugin. The terminal
      ## sets this only around the calls that start a move from its loop
      ## (`TuiSession.startingMoves`), and processes the landing as an event.
    deferredRequests*: seq[string]
      ## Requests that are ALWAYS left in flight on this channel (not only
      ## while `deferMoves` is set): sent, their future returned pending and
      ## completed when their answer is read — by `pollMove`, or by any
      ## synchronous read that meets it first. For answers a ViewModel already
      ## takes asynchronously and that the engine may take seconds to compute
      ## — the terminal defers `ct/load-flow` (`FlowVM.requestWindow` reads an
      ## acknowledgement-then-event answer, and a newer request supersedes an
      ## older one in the engine). Empty: none (every host but the terminal).
    pendingAnswers: Table[int, PendingAnswer]
      ## The deferred requests in flight, by `seq`.
    prefetching*: bool
      ## While set, EVERY request but a move is left in flight — sent through
      ## the `BackendService` adapter or through `sendDapRequest` alike — and
      ## its answer is kept for the stop (`stopAnswers`). A host sets it while
      ## it asks for a landed stop's panes, then builds the panes once the
      ## answers are in, from the kept answers (`stopAnswersOwed`), so the
      ## loop never waits for them. A synchronous caller gets a failed
      ## response with `prefetched: true` at once; a ViewModel's future is
      ## completed with the real answer when it arrives.
    stopAnswers: Table[string, JsonNode]
      ## The answers kept for the current stop, by command and arguments
      ## (`answerKey`): a request whose answer is kept is answered from here,
      ## with no round trip, until the host drops them (`dropStopAnswers`).
    answeredDeferred: int
      ## How many deferred requests have been answered — the host's cue to
      ## draw what their answers changed (`takeAnsweredDeferred`).
    moveSeq: int
      ## The `seq` of the move in flight; 0 for none.
    moveCmd: string
    moveFuture: Future[JsonNode]
    moveResponse: JsonNode
      ## The move's answer once read (by `pollMove` or by any synchronous read
      ## that met it first); nil while it is still in flight.
    readBuf: string
    readPos: int
      ## THE ONLY PLACE A BYTE FROM THE CHILD CAN BE HIDING.  See this module's
      ## header: ``osproc.outputStream`` is a buffered C ``FILE*`` on POSIX, so
      ## a bound built on ``select`` in front of it would sleep on data it had
      ## already read.  Reading the descriptor into this buffer is what makes
      ## "the pipe is empty" and "there is nothing to read" the same statement.

const
  InterruptPollMs = 50
    ## How long a bounded wait sleeps at a time when it has an ``interruptFd``.
    ##
    ## Not a latency: ``select`` returns the instant either fd is readable, so
    ## this only bounds how often the deadline itself is re-examined. It exists
    ## so a bound with no interrupt fd and a bound with one take the same code
    ## path.

# ---------------------------------------------------------------------------
# DAP wire-format I/O
# ---------------------------------------------------------------------------

proc watchesInterrupt*(b: DapReadBound): bool =
  ## Whether the interrupt half of this bound is fully specified.
  ##
  ## AN FD WITHOUT A CALLBACK IS NOT A HALF-FEATURE, it is a spin: `select`
  ## reports a readable fd on every turn until somebody reads the byte, and
  ## this module deliberately does not (see `onInterrupt`). So the fd is
  ## watched only when there is something to consume it.
  b.interruptFd >= 0 and b.onInterrupt != nil

proc isBounded(b: DapReadBound): bool =
  ## Whether this bound does anything at all. ``DapReadBound()`` does not.
  b.timeoutMs > 0 or b.watchesInterrupt

type
  ReadDeadline = object
    ## The clock ONE message's read runs on: ``budgetMs`` (``0`` = none) and
    ## the instant ``at`` it runs out. Carried down to ``awaitReadable`` rather
    ## than read off ``bound`` there, because an operation read
    ## (``untimedOperations``) and an ordinary one share a bound and not a
    ## clock.
    budgetMs: int
    at: MonoTime
    start: MonoTime
      ## When this read began: ``progressCapMs`` counts from here.

proc readDeadline(backend: DapStdioBackend; operation: bool): ReadDeadline =
  ## The clock for the message about to be read, starting now.
  let budget =
    if operation and backend.bound.untimedOperations: 0
    else: backend.bound.timeoutMs
  if budget > 0:
    let now = getMonoTime()
    ReadDeadline(budgetMs: budget,
                 at: now + initDuration(milliseconds = budget), start: now)
  else:
    ReadDeadline()

proc awaitReadable(backend: DapStdioBackend; deadline: ReadDeadline) =
  ## Block until the child's stdout has something on it, the deadline passes,
  ## or the interrupt fd says the user gave up.
  ##
  ## Returns normally on "there is a byte to read"; every other outcome is an
  ## exception, because a reader that got a "nothing happened" answer would
  ## have to invent what to do with it.
  ##
  ## A NO-OP WHEN THE BOUND IS THE ZERO VALUE, and that is the whole
  ## compatibility story: the caller then goes straight to the same blocking
  ## stream read it always did. The same holds for an untimed operation read
  ## with no interrupt fd: there is nothing for `select` to wait on but the
  ## pipe itself.
  if deadline.budgetMs <= 0 and not backend.bound.watchesInterrupt and
     backend.bound.onWait.isNil:
    return
  when not defined(posix):
    # No `select` here. The bound is accepted and not honoured rather than
    # refused, because the alternative is a platform that cannot construct the
    # object at all; the TUI that needs it is POSIX-only by construction (it
    # owns a termios).
    return
  else:
    let fd = backend.process.outputHandle
    var deadline = deadline
    var heard = backend.stderrCapture.bytesReceived()
    while true:
      var rs: TFdSet
      FD_ZERO(rs)
      FD_SET(fd, rs)
      var maxFd = fd
      if backend.bound.watchesInterrupt:
        FD_SET(backend.bound.interruptFd, rs)
        if backend.bound.interruptFd > maxFd:
          maxFd = backend.bound.interruptFd
      var sliceMs = InterruptPollMs
      if deadline.budgetMs > 0:
        var left = (deadline.at - getMonoTime()).inMilliseconds
        let cap = backend.bound.progressCapMs
        if cap > 0:
          # the engine's stderr is progress: the silence starts again
          let now = getMonoTime()
          let total = (now - deadline.start).inMilliseconds
          let said = backend.stderrCapture.bytesReceived()
          if said != heard:
            heard = said
            deadline.at = now + initDuration(milliseconds = deadline.budgetMs)
            left = deadline.budgetMs
          if total >= cap:
            raise newException(DapStalledError,
              "DapStdioBackend: the debug adapter sent no message in " &
              $cap & " ms, though it kept logging")
          left = min(left, cap - total)
        if left <= 0:
          raise newException(DapStalledError,
            "DapStdioBackend: the debug adapter sent nothing for " &
            $deadline.budgetMs & " ms")
        if left < sliceMs:
          sliceMs = int(left)
      var tv: Timeval
      tv.tv_sec = posix.Time(sliceMs div 1000)
      tv.tv_usec = Suseconds((sliceMs mod 1000) * 1000)
      let ready = posix.select(maxFd + 1, addr rs, nil, nil, addr tv)
      if ready < 0:
        if osLastError().cint == EINTR:
          # A signal arrived. Re-examine the deadline and go round; a `select`
          # that returned early is not a timeout.
          continue
        # ANYTHING ELSE HANDS THE READ BACK TO THE STREAM, which will report
        # the same fd's failure in the terms the caller already handles.
        # Spinning on a `select` that cannot succeed would turn a diagnosable
        # error into the hang this whole mechanism exists to remove.
        return
      if ready > 0 and FD_ISSET(fd, rs) != 0:
        return
      if ready > 0 and backend.bound.watchesInterrupt and
         FD_ISSET(backend.bound.interruptFd, rs) != 0:
        if backend.bound.onInterrupt():
          raise newException(DapInterruptedError,
            "DapStdioBackend: the read was interrupted by the user")
      if ready == 0 and not backend.bound.onWait.isNil:
        backend.bound.onWait()
      # Nothing to read yet. The next turn re-examines the deadline, and an
      # unbounded-but-watched read simply goes round again.

const
  ReadChunkBytes = 8192
    ## How much is taken off the pipe in one `read(2)`.
    ##
    ## Larger than a typical DAP message and smaller than a pipe's 64 KB
    ## capacity, so a chatty answer costs a handful of syscalls rather than one
    ## per byte — which is what the old `Stream.readLine` header parse did.

proc fillBuffer(backend: DapStdioBackend; deadline: ReadDeadline): bool =
  ## Take whatever the pipe has into `readBuf`. `false` means end of stream.
  ##
  ## THE ONE PLACE THIS PROCESS READS THE CHILD. `osproc.outputStream` is
  ## deliberately never used for reading (this module's header says why), so
  ## `awaitReadable`'s `select` and this buffer between them account for every
  ## byte the child has sent.
  awaitReadable(backend, deadline)
  if backend.readPos > 0 and backend.readPos == backend.readBuf.len:
    backend.readBuf.setLen(0)
    backend.readPos = 0
  var chunk = newString(ReadChunkBytes)
  when defined(posix):
    let got = posix.read(backend.process.outputHandle,
                         addr chunk[0], ReadChunkBytes)
  else:
    # No `select` on this platform either, so the stream's own buffering costs
    # nothing that is not already lost. See `awaitReadable`.
    let got = backend.process.outputStream.readData(addr chunk[0],
                                                    ReadChunkBytes)
  if got <= 0:
    return false
  chunk.setLen(got)
  backend.readBuf.add chunk
  true

proc nextByte(backend: DapStdioBackend; deadline: ReadDeadline): (bool, char) =
  ## One byte, from the buffer or from the pipe. `(false, _)` at end of stream.
  while backend.readPos >= backend.readBuf.len:
    if not backend.fillBuffer(deadline):
      return (false, '\0')
  let c = backend.readBuf[backend.readPos]
  inc backend.readPos
  (true, c)

proc readHeaderLine(backend: DapStdioBackend; deadline: ReadDeadline;
                    consumed: var bool): string =
  ## One ``\n``-terminated header line, with the ``\r`` stripped.
  ##
  ## Replaces ``Stream.readLine``, whose contract this reproduces exactly: the
  ## line terminator is consumed and not returned, a trailing ``\r`` is dropped,
  ## and a line of length zero is the blank separator that ends the headers.
  ## What it does NOT reproduce is one ``read(2)`` per character, and that is a
  ## side benefit rather than the reason — the reason is that a bounded read has
  ## to be able to see the bytes it is waiting for.
  result = ""
  while true:
    let (ok, c) = backend.nextByte(deadline)
    consumed = true
    if not ok:
      raise newException(IOError,
        "DapStdioBackend: the debug adapter closed its output stream" &
        " mid-header (partial line: " & escape(result) & ")")
    if c == '\n':
      break
    result.add c
  if result.len > 0 and result[^1] == '\r':
    result.setLen(result.len - 1)

proc readBody(backend: DapStdioBackend; length: int;
              deadline: ReadDeadline; consumed: var bool): string =
  ## Exactly `length` bytes of message body.
  ##
  ## LOOPED, which is a fix in its own right: a pipe hands over at most one
  ## buffer at a time, so a body larger than the pipe's capacity reached the old
  ## single `readData` short and was reported as a malformed message rather than
  ## being completed.
  result = newString(length)
  var have = 0
  while have < length:
    while backend.readPos >= backend.readBuf.len:
      if not backend.fillBuffer(deadline):
        raise newException(IOError,
          "DapStdioBackend: expected " & $length &
          " bytes but the stream ended after " & $have)
    let available = backend.readBuf.len - backend.readPos
    let take = min(available, length - have)
    copyMem(addr result[have], addr backend.readBuf[backend.readPos], take)
    inc backend.readPos, take
    inc have, take
    consumed = true

proc readOneMessage(backend: DapStdioBackend; deadline: ReadDeadline;
                    consumed: var bool): JsonNode =
  ## The body of `readDapMessage`, with `consumed` saying whether any byte of
  ## this message has been taken off the stream yet.
  ##
  ## Split out so the caller can tell "the peer went quiet BEFORE a message"
  ## from "the peer went quiet HALFWAY THROUGH one". The first is recoverable;
  ## the second is what `DapStdioBackend.broken` is about.
  var contentLength = -1
  # Read headers — DAP allows multiple headers but in practice only
  # Content-Length is sent.  We loop until we hit the empty \r\n line.
  # Unknown DAP headers are permitted. Engine diagnostics are read from a
  # separate pipe; skipping lines cannot repair bytes interleaved into a body.
  while true:
    let headerLine = backend.readHeaderLine(deadline, consumed)
    if headerLine.len == 0:
      # Empty line (after stripping the \n / \r\n) marks end of headers.
      break
    if headerLine.startsWith("Content-Length:"):
      let parts = headerLine.split(":")
      if parts.len >= 2:
        contentLength = parseInt(parts[1].strip())

  if contentLength < 0:
    raise newException(IOError,
      "DapStdioBackend: missing Content-Length header in DAP message")

  parseJson(backend.readBody(contentLength, deadline, consumed))

proc diagnosticTail*(backend: DapStdioBackend): string =
  ## The engine's recent stderr, separate from protocol bytes. A truncated
  ## tail explicitly says so. Reading it does not consume or reorder DAP.
  if backend.closed: backend.closedDiagnostics
  else: backend.stderrCapture.diagnosticTail()

proc readDapMessage*(backend: DapStdioBackend;
                     operation = false): JsonNode =
  ## Read one complete DAP message from the child's stdout (blocking).
  ##
  ## Parses the ``Content-Length`` header, skips the blank separator line,
  ## then reads exactly that many bytes of JSON body.
  ##
  ## Raises IOError if the stream is closed or the header is malformed,
  ## ``DapStalledError`` when ``bound.timeoutMs`` passes with nothing arriving,
  ## and ``DapInterruptedError`` when ``bound.onInterrupt`` says to stop.
  ##
  ## THE DEADLINE IS PER MESSAGE and starts here, so a session that is making
  ## progress never accumulates one.
  ##
  ## ``operation``: this read waits for an engine operation that is silent by
  ## design until it finishes (see ``DapReadBound.untimedOperations``). It is
  ## untimed when the bound says so; when it is timed and runs out, the channel
  ## is declared dead (``abandonedOperation``).
  if backend.refusal.len > 0:
    raise newException(IOError, backend.refusal)
  if backend.broken:
    raise newException(DapStalledError,
      "DapStdioBackend: this channel was abandoned part way through a" &
      " message and cannot be resynchronised")
  if backend.abandonedOperation:
    raise newException(DapStalledError,
      "DapStdioBackend: an earlier engine operation was abandoned before it" &
      " answered; its late answer cannot be told from a later request's")
  let deadline = backend.readDeadline(operation)
  var consumed = false
  try:
    result = readOneMessage(backend, deadline, consumed)
  except DapStalledError, DapInterruptedError:
    let error = getCurrentException()
    # AN ABANDONED OPERATION LEAVES ITS ANSWER BEHIND, whether the clock or
    # the user gave up on it. See `abandonedOperation`.
    if operation:
      backend.abandonedOperation = true
    if consumed:
      backend.broken = true
    if error of DapStalledError:
      backend.stalled = true
      let diagnostic = backend.diagnosticTail()
      if diagnostic.len > 0:
        error.msg.add("\nreplay-server stderr:\n" & diagnostic)
      # WHAT THE ENGINE WAS DOING, captured now, before anything tears it
      # down — when `engine_stall_dump.StallDiagnosticsEnvVar` asks for it
      # (the test lanes do), so a stall on a CI runner says whether the
      # engine was hung or starved.
      let dump = dumpEngineState(backend.process.processID, error.msg)
      if dump.len > 0:
        error.msg.add("\nengine state: " & dump)
    raise
  except CatchableError as error:
    # ABANDONED PART WAY THROUGH: the stream is no longer at a message
    # boundary, so nothing after this can be parsed. Say so once, here, rather
    # than letting every later read report a different piece of nonsense.
    if consumed:
      backend.broken = true
    let diagnostic = backend.diagnosticTail()
    if diagnostic.len > 0:
      error.msg.add("\nreplay-server stderr:\n" & diagnostic)
    raise

proc stderrBytes*(backend: DapStdioBackend): int =
  ## How many bytes the engine has written to stderr so far: its workers log
  ## as they go, so a count that moves is an engine that is working
  ## (`DapReadBound.progressCapMs`).
  if backend.closed: 0 else: backend.stderrCapture.bytesReceived()

proc stalledError*(backend: DapStdioBackend; budgetMs: int): ref DapStalledError =
  ## The stall a caller that watches the clock itself declares (a host that
  ## reads only what is readable, and so never blocks in `readDapMessage`):
  ## the same message, the same engine diagnostics and the same `stalled`
  ## mark (the teardown kills rather than waits) as a timed-out read.
  result = newException(DapStalledError,
    "DapStdioBackend: the debug adapter sent nothing for " & $budgetMs & " ms")
  backend.stalled = true
  let diagnostic = backend.diagnosticTail()
  if diagnostic.len > 0:
    result.msg.add("\nreplay-server stderr:\n" & diagnostic)
  let dump = dumpEngineState(backend.process.processID, result.msg)
  if dump.len > 0:
    result.msg.add("\nengine state: " & dump)

proc writeDapMessage*(backend: DapStdioBackend; msg: JsonNode) =
  ## Write a DAP message to the child's stdin using the wire format.
  ##
  ## Raises `IOError` once the channel is `close`d (M76: *Stop* ends a
  ## session while a host may still hold it): the child's stdin is released
  ## then, and writing to it would be a write through a freed stream, not an
  ## error a caller can handle.
  if backend.refusal.len > 0:
    raise newException(IOError, backend.refusal)
  if backend.closed:
    raise newException(IOError,
      "DapStdioBackend: the replay channel is closed (the session ended)")
  let body = $msg
  let header = "Content-Length: " & $body.len & "\r\n\r\n"
  let stream = backend.process.inputStream
  stream.write(header)
  stream.write(body)
  stream.flush()

# ---------------------------------------------------------------------------
# Request / response
# ---------------------------------------------------------------------------

const SilentOperationCommands* = [
    "next", "stepIn", "stepOut", "continue", "stepBack", "reverseContinue",
    "ct/reverseStepIn", "ct/reverseStepOut"]
  ## The requests the engine answers only once the move has LANDED, so the
  ## wait for their response is an operation read (see
  ## ``DapReadBound.untimedOperations``).
  ##
  ## Exactly the step actions of ``dap_command_to_step_action``
  ## (``src/db-backend/src/dap_server.rs``). Each reaches ``Handler::step``,
  ## or, for ``next`` / ``stepBack`` / ``stepIn`` / ``stepOut``, the
  ## column-aware ``next_or_step_back_dap`` / ``step_in_or_out_dap``
  ## (``src/db-backend/src/dap_handler.rs``), and all of them have one shape:
  ## move — silently, for as long as the recording takes — then
  ## ``complete_move`` sends ``stopped`` and ``ct/complete-move``, and only
  ## then ``respond_dap``. So by the time the response is read, the move's events
  ## are already queued, and the caller's ``waitForEvent("stopped")`` finds
  ## them there without another silent wait.
  ##
  ## NOT the jumps (``ct/source-line-jump``, ``ct/source-call-jump``, …):
  ## their error paths do not respond at all, so ``awaitJump`` deliberately
  ## takes silence there for "no step reaches that line", under its own
  ## ``LineJumpQuietMs``.

const DeferredMoveCommands* = @SilentOperationCommands & @[
    "ct/timeline-seek", "ct/goto-ticks"]
  ## The requests `deferMoves` leaves in flight: the steps, and the seeks the
  ## timeline sends. Every one is answered in the same shape — the move, then
  ## ``stopped`` and ``ct/complete-move``, then the response
  ## (``Handler::goto_ticks`` in ``src/db-backend/src/dap_handler.rs`` calls
  ## ``complete_move`` before ``respond_dap``) — so the response is the
  ## moment the move has landed and its events are already read.

proc noteMoveAnswer(backend: DapStdioBackend; msg: JsonNode): bool

proc noteAnswer(backend: DapStdioBackend; msg: JsonNode): bool =
  ## Keep `msg` when it answers the move in flight or a deferred request.
  if msg.getOrDefault("type").getStr("") != "response":
    return false
  let requestSeq = msg.getOrDefault("request_seq").getInt(-1)
  if backend.pendingAnswers.hasKey(requestSeq):
    let pending = backend.pendingAnswers[requestSeq]
    backend.pendingAnswers.del(requestSeq)
    inc backend.answeredDeferred
    if pending.forStop:
      backend.stopAnswers[pending.key] = msg
    if not pending.future.isNil and not pending.future.finished:
      pending.future.complete(msg)
    return true
  backend.noteMoveAnswer(msg)

proc noteMoveAnswer(backend: DapStdioBackend; msg: JsonNode): bool =
  ## Keep `msg` when it answers the move in flight. Any read may meet it — a
  ## synchronous request sent while the move was in flight reads past it to
  ## its own answer — so every read loop offers responses here first.
  if backend.moveSeq > 0 and backend.moveResponse.isNil and
     msg.getOrDefault("type").getStr("") == "response" and
     msg.getOrDefault("request_seq").getInt(-1) == backend.moveSeq:
    backend.moveResponse = msg
    return true
  false

const LateAnswers* = ["ct/load-flow"]
  ## Answers a stop is drawn without: asked for with the stop's panes, but
  ## not waited for by them (`stopAnswersOwed`) — the flow window can take
  ## seconds, and the editor draws it when it arrives.

func answerKey(command: string; args: JsonNode): string =
  ## What a kept answer is found by: the command and its arguments, exactly.
  command & "\x00" & (if args.isNil: "" else: $args)

proc keptAnswer*(backend: DapStdioBackend; command: string;
                 args: JsonNode): JsonNode =
  ## The answer kept for this stop for exactly this request, or nil.
  backend.stopAnswers.getOrDefault(answerKey(command, args), nil)

proc sendDapRequest*(backend: DapStdioBackend; command: string;
                     args: JsonNode = newJObject()): JsonNode =
  ## Send a DAP request and block until the matching response arrives.
  ##
  ## Any events received while waiting are appended to ``eventQueue``
  ## so the caller can inspect them afterwards.
  ##
  ## Returns the full DAP response JSON object.  The caller should check
  ## ``result["success"]`` to detect errors.
  ##
  ## The wait for a ``SilentOperationCommands`` request's response is an
  ## operation read: untimed when ``bound.untimedOperations`` says so.
  let operation = command in SilentOperationCommands
  # ROUTED FIRST, so a kept answer is this process's: the key includes the
  # thread id the request goes out with.
  let args = routedArgs(args, backend.routingThreadId)
  # A KEPT ANSWER is this stop's answer to this very request.
  let kept = backend.keptAnswer(command, args)
  if not kept.isNil:
    return kept
  inc backend.seqCounter
  let seqId = backend.seqCounter

  let request = %*{
    "seq": seqId,
    "type": "request",
    "command": command,
    "arguments": args,
  }
  backend.writeDapMessage(request)
  if backend.prefetching and command notin DeferredMoveCommands:
    # Asked while the host prefetches a stop: left in flight, its answer
    # kept, and this caller told so at once (what it builds is not drawn).
    backend.pendingAnswers[seqId] =
      PendingAnswer(key: answerKey(command, args), forStop: true)
    return %*{"type": "response", "command": command, "request_seq": seqId,
              "success": false, "prefetched": true,
              "message": "asked ahead; answered when it arrives"}

  # Read messages until we find the response matching our sequence number.
  while true:
    let msg = backend.readDapMessage(operation)
    let msgType = msg.getOrDefault("type").getStr("")
    if msgType == "response" and
       msg.getOrDefault("request_seq").getInt(-1) == seqId:
      return msg
    elif msgType == "event":
      backend.eventQueue.add(msg)
      backend.undelivered.add(msg)
    else:
      discard backend.noteAnswer(msg)
    # Ignore other messages (e.g. reverse requests from the server).

proc sendDapRequestNoResponse*(backend: DapStdioBackend; command: string;
                                args: JsonNode = newJObject()): int
                                {.discardable.} =
  ## Send a DAP request and return without reading its reply.  Returns the
  ## request's ``seq``.
  ##
  ## This does NOT mean the command is unanswered.  ``ct/calltrace-jump``,
  ## ``ct/event-jump`` and ``ct/trace-jump`` each end in ``respond_dap`` and
  ## do send a response; the earlier claim here that they "only send events"
  ## described a real defect in the engine that has since been fixed, and the
  ## note outlived it.
  ##
  ## What this proc is for is the caller that wants to synchronise on the
  ## ``stopped`` / ``ct/complete-move`` events rather than on the response.
  ## The response is left in the stream; ``waitForEvent`` skips non-event
  ## messages, so it is discarded harmlessly rather than desynchronising the
  ## next read.
  ##
  ## The caller should follow up with ``waitForEvent`` to consume the
  ## events emitted by the handler.
  ##
  ## The ``seq`` is returned for the caller whose event may never come: a
  ## request the engine can REFUSE, which it does with a response and no
  ## event, passes it to ``waitForEvent`` as ``answerOf`` so that the refusal
  ## ends the wait.  DISCARDABLE because every other caller synchronises on
  ## events its request always produces and has no use for it.
  let args = routedArgs(args, backend.routingThreadId)
  inc backend.seqCounter
  let seqId = backend.seqCounter
  result = seqId

  let request = %*{
    "seq": seqId,
    "type": "request",
    "command": command,
    "arguments": args,
  }
  backend.writeDapMessage(request)

proc requestRefusalText*(response: JsonNode): string =
  ## The sentence a refused DAP response carries: its ``message`` (the
  ## engine's own words — ``send_failed_response`` puts the handler's error
  ## there), stripped; or, when it carries none, a sentence naming the
  ## command, so a refusal is never reported as an empty string.
  if response.isNil or response.kind != JObject:
    return "the engine refused the request without saying why"
  result = response.getOrDefault("message").getStr("").strip()
  if result.len == 0:
    result = "the engine refused '" &
      response.getOrDefault("command").getStr("the request") &
      "' without saying why"

proc waitForEvent*(backend: DapStdioBackend; eventName: string;
                   maxMessages: int = 50; operation = false;
                   accept: proc(event: JsonNode): bool = nil;
                   answerOf = -1): JsonNode =
  ## Wait for a specific DAP event by name.
  ##
  ## First checks the buffered ``eventQueue``; if not found, reads new
  ## messages (blocking) up to ``maxMessages`` attempts.
  ##
  ## Returns the event JSON.  Raises ValueError if the event is not
  ## observed within the message budget.
  ##
  ## THE MESSAGE BUDGET IS NOT A CLOCK, and CTUI-14 did not turn it into one.
  ## It bounds how many messages this may skip, which is a bound on a peer that
  ## is CHATTY; the clock that bounds a peer that has gone QUIET is
  ## ``backend.bound.timeoutMs``, applied per message inside
  ## ``readDapMessage``.  Both are needed and neither implies the other: the
  ## wedge this module's header records had a budget of 50 and used none of it,
  ## because it never completed a single message.
  ##
  ## ``operation``: the event is the answer to an engine operation that is
  ## silent by design until it finishes (a sweep's ``ct/tracepoint-results``),
  ## so each read is an operation read (``readDapMessage``).
  ##
  ## ``accept``: when given, an ``eventName`` event it rejects is NOT the
  ## answer being waited for — an earlier request's late answer — and is
  ## DISCARDED: dropped from ``eventQueue``, or, read off the stream, delivered
  ## to the subscribers like every event (``undelivered``) and neither queued
  ## nor returned. A queued one would otherwise be returned to the next
  ## caller that waits for the same name.
  ##
  ## ``answerOf``: the ``seq`` of the request (``sendDapRequestNoResponse``)
  ## whose answer the event is. When given, that request's RESPONSE also ends
  ## the wait, because the engine may answer with the response alone:
  ##
  ##   * ``success: false`` — the engine refused the request and will send no
  ##     event for it: raises ``DapRequestRefusedError`` with its sentence
  ##     (``requestRefusalText``). Without this a refused request was waited
  ##     on for ever wherever the read has no clock (an attended terminal),
  ##     and declared a dead channel wherever it has one.
  ##   * ``success: true`` with no accepted event before it — a protocol
  ##     violation, since the handlers this serves send their event BEFORE
  ##     their response (``Handler::run_tracepoints``): raises ``ValueError``
  ##     naming it, rather than waiting for an event that cannot follow.
  ##
  ## Only a response whose ``request_seq`` IS ``answerOf`` counts: an earlier
  ## request's late response — a sweep whose wait ran out of its message
  ## budget and whose answer is still in the stream — is skipped as every
  ## response here always was. Events read before the response are queued
  ## and delivered exactly as without it.
  proc wanted(event: JsonNode): bool =
    accept.isNil or accept(event)

  # Check the buffer first.
  var i = 0
  while i < backend.eventQueue.len:
    if backend.eventQueue[i].getOrDefault("event").getStr("") == eventName:
      let event = backend.eventQueue[i]
      backend.eventQueue.delete(i)
      if wanted(event):
        return event
      continue
    inc i

  # Read new messages.
  for _ in 0 ..< maxMessages:
    let msg = backend.readDapMessage(operation)
    let msgType = msg.getOrDefault("type").getStr("")
    if msgType == "event":
      backend.undelivered.add(msg)
      if msg.getOrDefault("event").getStr("") == eventName:
        if wanted(msg):
          return msg
      else:
        backend.eventQueue.add(msg)
    elif msgType == "response" and answerOf >= 0 and
         msg.getOrDefault("request_seq").getInt(-1) == answerOf:
      let success = msg.getOrDefault("success")
      if success.isNil or success.kind != JBool or success.getBool():
        raise newException(ValueError,
          "DapStdioBackend: the engine answered '" &
          msg.getOrDefault("command").getStr("") & "' without the '" &
          eventName & "' event it sends before that answer")
      raise newException(DapRequestRefusedError, requestRefusalText(msg))
    else:
      discard backend.noteAnswer(msg)
    # Every other response is ignored: another request's, left in the stream
    # by a caller that synchronised on events (`sendDapRequestNoResponse`).

  raise newException(ValueError,
    "DapStdioBackend: did not receive '" & eventName &
    "' event within " & $maxMessages & " messages")

const
  LaunchFailedEvent* = "ct/launch-failed"
    ## The event ``replay-server`` uses to report a failure for a ``launch``
    ## it has already acknowledged — ``dap_server::LAUNCH_FAILED_EVENT``.
    ##
    ## NOT ``ct/notification``.  That event carries kind-``Error``
    ## notifications for recordings that opened PERFECTLY WELL — the engine's
    ## ``complete_move`` emits one when the first step has a recorded error
    ## event ("recorded error on step #N: …") — so a handshake that ended on
    ## every error notification would refuse working recordings.  That is the
    ## same conflation this whole change undoes, pointing the other way, and
    ## the reason the engine emits a separate event beside the notification
    ## rather than asking a reader to guess which kind-2 is which.

proc launchRefusalText*(event: JsonNode): string =
  ## The refusal text carried by a ``ct/launch-failed`` event, or ``""`` for
  ## every other message.
  if event.isNil or event.kind != JObject: return ""
  if event.getOrDefault("event").getStr("") != LaunchFailedEvent: return ""
  let body = event.getOrDefault("body")
  if body.isNil or body.kind != JObject: return ""
  result = body.getOrDefault("message").getStr("").strip()

proc waitForEventOrRefusal*(backend: DapStdioBackend; eventName: string;
                            maxMessages: int = 50): JsonNode =
  ## ``waitForEvent``, except that a stated refusal ENDS THE WAIT instead of
  ## being buffered and waited past.
  ##
  ## Raises ``DapLaunchRefusedError`` carrying the engine's own text when a
  ## ``ct/launch-failed`` arrives first.  Everything else is ``waitForEvent``'s
  ## behaviour unchanged, including both of its bounds: the message budget here
  ## and the per-message clock inside ``readDapMessage``.
  ##
  ## This is deliberately NOT folded into ``waitForEvent``.  A re-launch
  ## mid-session can fail without that being a reason to abandon whatever the
  ## caller was waiting for; during the HANDSHAKE the refusal is the answer to
  ## what we are waiting for, and that is the one place this belongs.
  for i in 0 ..< backend.eventQueue.len:
    if backend.eventQueue[i].getOrDefault("event").getStr("") == eventName:
      result = backend.eventQueue[i]
      backend.eventQueue.delete(i)
      return
  for i in 0 ..< backend.eventQueue.len:
    let refusal = launchRefusalText(backend.eventQueue[i])
    if refusal.len > 0:
      raise newException(DapLaunchRefusedError, refusal)

  for _ in 0 ..< maxMessages:
    let msg = backend.readDapMessage()
    if msg.getOrDefault("type").getStr("") == "event":
      backend.undelivered.add(msg)
      if msg.getOrDefault("event").getStr("") == eventName:
        return msg
      let refusal = launchRefusalText(msg)
      if refusal.len > 0:
        # Queued as well as raised: the refusal is still an event the
        # `BackendService` subscribers are owed, and a caller that catches
        # this and keeps the session must not find it missing.
        backend.eventQueue.add(msg)
        raise newException(DapLaunchRefusedError, refusal)
      backend.eventQueue.add(msg)

  raise newException(ValueError,
    "DapStdioBackend: did not receive '" & eventName &
    "' event within " & $maxMessages & " messages")

proc drainEvents*(backend: DapStdioBackend): seq[JsonNode] =
  ## Return and clear all buffered events.
  ##
  ## Clears `eventQueue` only: an event drained here is still delivered to
  ## the `BackendService` subscribers (see `undelivered`).
  result = backend.eventQueue
  backend.eventQueue = @[]

proc takeUndelivered*(backend: DapStdioBackend): seq[JsonNode] =
  ## The events no subscriber has seen yet, in arrival order; clears them.
  result = backend.undelivered
  backend.undelivered = @[]

proc subscriberEnvelope*(event: JsonNode): JsonNode =
  ## A DAP event in the envelope `BackendService` subscribers read:
  ## `{"kind": <event name>, "data": <body>}` — `RealBackendService`'s shape
  ## (`real_backend.nim`), which every `onEvent` handler in the ViewModel
  ## layer already accepts.
  result = %*{"kind": event.getOrDefault("event").getStr("")}
  let body = event.getOrDefault("body")
  result["data"] = if body.isNil: newJObject() else: body

proc deliverPendingEvents*(backend: DapStdioBackend) =
  ## Deliver already-read events outside the raw protocol read loops. Raw
  ## waiters retain their independent eventQueue; before subscription, the
  ## subscriber debt stays pending. Nested requests are drained by the outer
  ## dispatcher after the older batch, preserving arrival order.
  if backend.closed or backend.deliveringEvents or backend.eventHandlers.len == 0:
    return
  backend.deliveringEvents = true
  defer: backend.deliveringEvents = false
  while backend.undelivered.len > 0:
    let pending = backend.takeUndelivered()
    var index = 0
    try:
      while index < pending.len:
        let envelope = subscriberEnvelope(pending[index])
        let handlers = backend.eventHandlers
        for handler in handlers:
          if backend.closed: return
          handler(envelope)
        inc index
    except:
      # A failed callback must not lose later events, including ones queued
      # by a nested request. Do not retry the callback's own side effects.
      if index + 1 < pending.len:
        backend.undelivered = pending[index + 1 .. ^1] & backend.undelivered
      raise

# ---------------------------------------------------------------------------
# A move left in flight (`deferMoves`)
# ---------------------------------------------------------------------------

proc deferredInFlight*(backend: DapStdioBackend): int =
  ## How many deferred requests (`deferredRequests`) await their answer.
  backend.pendingAnswers.len

proc stopAnswersOwed*(backend: DapStdioBackend): int =
  ## How many of the requests sent while prefetching are still unanswered.
  for pending in backend.pendingAnswers.values:
    if pending.forStop: inc result

proc dropStopAnswers*(backend: DapStdioBackend) =
  ## Forget the kept answers: the stop they answered has been drawn (or the
  ## debugger has left it).
  backend.stopAnswers.clear()

proc takeAnsweredDeferred*(backend: DapStdioBackend): int =
  ## How many deferred requests were answered since the last call; their
  ## events are delivered to the subscribers first.
  backend.deliverPendingEvents()
  result = backend.answeredDeferred
  backend.answeredDeferred = 0

proc awaitDeferred*(backend: DapStdioBackend) =
  ## Block until every deferred request is answered (a replayed journal at
  ## its end, which owes the final frame every answer).
  while backend.pendingAnswers.len > 0 and not backend.closed:
    let msg = backend.readDapMessage(operation = true)
    if msg.getOrDefault("type").getStr("") == "event":
      backend.eventQueue.add(msg)
      backend.undelivered.add(msg)
    else:
      discard backend.noteAnswer(msg)

proc moveInFlight*(backend: DapStdioBackend): bool =
  ## A deferred move was sent and its answer has not been taken yet
  ## (`takeLandedMove`) — whether or not it has arrived.
  backend.moveSeq > 0

proc moveLanded*(backend: DapStdioBackend): bool =
  ## The move in flight has been answered: its events are queued and its
  ## response is waiting for `takeLandedMove`.
  backend.moveSeq > 0 and not backend.moveResponse.isNil

proc moveCommand*(backend: DapStdioBackend): string =
  ## The command of the move in flight; "" for none.
  if backend.moveSeq > 0: backend.moveCmd else: ""

proc outputFd*(backend: DapStdioBackend): cint =
  ## The child's stdout, for a host that selects on it beside its own input
  ## (readable: `pollMove` has something to read). -1 once closed.
  if backend.closed or backend.refusal.len > 0: -1
  else: cint(backend.process.outputHandle)

proc readable*(backend: DapStdioBackend): bool =
  ## Whether a read would not wait: a byte is in `readBuf`, or on the pipe.
  if backend.readPos < backend.readBuf.len:
    return true
  when defined(posix):
    let fd = backend.process.outputHandle
    var rs: TFdSet
    FD_ZERO(rs)
    FD_SET(fd, rs)
    var tv: Timeval
    posix.select(fd + 1, addr rs, nil, nil, addr tv) > 0
  else:
    false

proc pollMove*(backend: DapStdioBackend): bool =
  ## Read whatever the engine has already sent, WITHOUT WAITING for more, and
  ## say whether the move in flight has landed.
  ##
  ## Never waits for a message to START: it reads only while the pipe (or the
  ## buffer) has bytes. A message that has started is read to its end, as
  ## every read here is — the engine writes each message whole, so that wait
  ## is the length of one write, and `bound.timeoutMs` still ends it if the
  ## engine dies half way. Events are queued and owed to the subscribers
  ## exactly as a synchronous read queues them.
  ##
  ## Raises what `readDapMessage` raises: the engine exited (`IOError`) or the
  ## channel was declared dead.
  if backend.moveSeq == 0 and backend.pendingAnswers.len == 0:
    return false
  while (backend.moveSeq > 0 and backend.moveResponse.isNil or
         backend.pendingAnswers.len > 0) and not backend.closed and
        backend.readable():
    let msg = backend.readDapMessage(operation = true)
    if msg.getOrDefault("type").getStr("") == "event":
      backend.eventQueue.add(msg)
      backend.undelivered.add(msg)
    else:
      discard backend.noteAnswer(msg)
  backend.moveSeq > 0 and not backend.moveResponse.isNil

proc awaitMove*(backend: DapStdioBackend): JsonNode =
  ## Block until the move in flight lands, and return its response (not yet
  ## taken). The synchronous fallback: a teardown, or a second move asked for
  ## while one is in flight by a caller that cannot wait for the loop.
  while backend.moveSeq > 0 and backend.moveResponse.isNil:
    let msg = backend.readDapMessage(operation = true)
    if msg.getOrDefault("type").getStr("") == "event":
      backend.eventQueue.add(msg)
      backend.undelivered.add(msg)
    else:
      discard backend.noteAnswer(msg)
  backend.moveResponse

proc takeLandedMove*(backend: DapStdioBackend): JsonNode =
  ## The landed move's response, its future completed with it and its events
  ## delivered to the subscribers; the backend has no move in flight after
  ## this. Nil when nothing has landed.
  if backend.moveSeq == 0 or backend.moveResponse.isNil:
    return nil
  result = backend.moveResponse
  let fut = backend.moveFuture
  backend.moveSeq = 0
  backend.moveCmd = ""
  backend.moveResponse = nil
  backend.moveFuture = nil
  backend.deliverPendingEvents()
  if not fut.isNil and not fut.finished:
    fut.complete(result)

proc abandonMove*(backend: DapStdioBackend) =
  ## Give up on the move in flight (the channel failed under it). Its answer
  ## may still arrive, and would be taken for a later operation's, so the
  ## channel is declared dead (`abandonedOperation`); the future is completed
  ## with a failed response so nothing waits on it.
  if backend.moveSeq == 0:
    return
  let fut = backend.moveFuture
  let command = backend.moveCmd
  backend.moveSeq = 0
  backend.moveCmd = ""
  backend.moveResponse = nil
  backend.moveFuture = nil
  backend.abandonedOperation = true
  if not fut.isNil and not fut.finished:
    fut.complete(%*{"type": "response", "command": command,
                    "success": false,
                    "message": "the move was abandoned: the channel failed"})

proc hasQueuedEvent*(backend: DapStdioBackend; eventName: string): bool =
  ## Whether `eventName` is waiting in `eventQueue` (a `waitForEvent` for it
  ## would return without reading).
  for event in backend.eventQueue:
    if event.getOrDefault("event").getStr("") == eventName:
      return true
  false

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

proc startReplayServer*(replayServerBin: string;
                        tracePath: string = "";
                        bound: DapReadBound = DapReadBound(
                          interruptFd: -1)): DapStdioBackend =
  ## Spawn a ``replay-server dap-server --stdio`` child process.
  ##
  ## ``replayServerBin`` is the absolute path to the replay-server binary.
  ## ``tracePath`` is optional — if the server needs to know the trace
  ## folder at launch time, pass it; otherwise configure it via the DAP
  ## ``launch`` request.
  ##
  ## The child's stdin/stdout are captured for DAP communication.
  ## stderr is drained independently, retaining a bounded diagnostic tail.
  ## DAP framing cannot tolerate diagnostic writes inside a header or body.
  if not fileExists(replayServerBin):
    raise newException(IOError,
      "DapStdioBackend: replay-server binary not found at: " & replayServerBin)

  var args = @["dap-server", "--stdio"]

  let process = startProcess(
    replayServerBin,
    args = args,
    options = {},
  )

  try:
    result = DapStdioBackend(
      process: process,
      seqCounter: 0,
      eventQueue: @[],
      bound: bound,
      stderrCapture: startStderrCapture(process.errorHandle),
    )
  except:
    if process.running:
      process.kill()
      discard process.waitForExit()
    process.close()
    raise

proc newRefusedBackend*(refusal: string): DapStdioBackend =
  ## The channel of a recording the engine refused: already closed, with no
  ## child behind it, so a session built over it is a session whose replay has
  ## ended (`TuiSession.ended`) and no entry point writes to it. Whatever still
  ## asks is told the engine's own sentence, not that "the session ended".
  ##
  ## The native front-ends open a recording that carries graphics over one of
  ## these when the engine refuses it, as the desktop shows that recording's
  ## Visual Replay panes (Visual-Replay.md § The terminal and the GPUI window).
  DapStdioBackend(closed: true, refusal: refusal)

proc isClosed*(backend: DapStdioBackend): bool =
  ## Whether `close` has run: the child was ended and its handles released.
  ## Every request after it fails, so a host asks this first.
  backend.closed

proc close*(backend: DapStdioBackend) =
  ## Terminate the replay-server child process.
  ## Attempts a graceful shutdown first (close stdin), then kills — except for
  ## an engine that already ran out its read budget (``stalled``), which is
  ## killed at once.
  ## Idempotent: the process's handles are released once.
  if backend.closed:
    return
  backend.closed = true
  backend.eventHandlers = @[]
  try:
    if backend.process.running:
      try:
        backend.process.inputStream.close()
      except CatchableError:
        discard
      # waitForExit returns -1 on timeout; it does not raise. Reap a child
      # that ignored stdin EOF before releasing its handles.
      if backend.stalled:
        backend.process.kill()
        discard backend.process.waitForExit()
      elif backend.process.waitForExit(timeout = 3000) == -1:
        backend.process.kill()
        discard backend.process.waitForExit()
  finally:
    backend.closedDiagnostics = backend.stderrCapture.stop()
    backend.process.close()

# ---------------------------------------------------------------------------
# BackendService adapter
# ---------------------------------------------------------------------------

proc toBackendService*(backend: DapStdioBackend): BackendService =
  ## Wrap a DapStdioBackend as a BackendService so it can be injected
  ## into SessionViewModel and the store layer.
  ##
  ## Because this is synchronous/blocking and BackendService.sendProc
  ## returns a Future, we create already-completed futures.
  ##
  ## Note: The BackendService expects DAP-compatible command names like
  ## ``"next"``, ``"stepIn"``, ``"ct/load-locals"``.  The sendProc here
  ## maps them to DAP commands understood by replay-server.  Step
  ## commands use standard DAP names (next, stepBack, stepIn, stepOut,
  ## continue, reverseContinue) directly.
  let b = backend  # capture for closures

  let sendProc = proc(command: string;
                      requested: JsonNode): BackendFuture[JsonNode] =
    # Routed here as well as in the primitives (idempotent), so the answer
    # keys below are the routed request's.
    let args = routedArgs(requested, b.routingThreadId)
    # A refused recording answers what the session's own construction asks
    # with a failed response carrying the engine's sentence: the ViewModels
    # already read a failed response, and building them is what shows the
    # recording's graphics.
    if b.refusal.len > 0:
      var refused = newFuture[JsonNode]("DapStdioBackend.send")
      refused.complete(%*{"type": "response", "command": command,
                          "success": false, "message": b.refusal})
      return refused
    # A MOVE WHILE ANOTHER IS IN FLIGHT waits for the first to land: the
    # engine answers in order, and two moves in flight would leave two sets
    # of `stopped`/`ct/complete-move` for one landing to consume. The loop
    # that defers moves holds its input while one is in flight, so this is
    # the fallback for a caller that cannot wait for the loop.
    if b.moveSeq > 0 and command in DeferredMoveCommands:
      discard b.awaitMove()
      discard b.takeLandedMove()
    let kept = b.keptAnswer(command, args)
    if not kept.isNil and command notin DeferredMoveCommands:
      # This stop's answer to this very request, kept from the prefetch.
      var answered = newFuture[JsonNode]("DapStdioBackend.send(" & command & ")")
      answered.complete(kept)
      return answered
    if command in b.deferredRequests or
       (b.prefetching and command notin DeferredMoveCommands):
      # LEFT IN FLIGHT: answered later (`noteAnswer`), and, while
      # prefetching, its answer kept for the stop.
      let fut = newFuture[JsonNode]("DapStdioBackend.send(" & command & ")")
      b.pendingAnswers[b.sendDapRequestNoResponse(command, args)] =
        PendingAnswer(future: fut, key: answerKey(command, args),
                      forStop: b.prefetching and command notin LateAnswers)
      return fut
    if b.deferMoves and command in DeferredMoveCommands:
      # LEFT IN FLIGHT: sent, and answered later by `takeLandedMove`.
      let fut = newFuture[JsonNode]("DapStdioBackend.send(" & command & ")")
      b.moveSeq = b.sendDapRequestNoResponse(command, args)
      b.moveCmd = command
      b.moveFuture = fut
      b.moveResponse = nil
      return fut
    # The BackendService interface uses CT-prefixed command names.
    # We forward them as-is; replay-server recognises both DAP standard
    # commands and ct/* custom commands.
    let resp = b.sendDapRequest(command, args)
    # THE EVENTS THIS REQUEST PRODUCED ARE DELIVERED BEFORE ITS REPLY, which
    # is the order the engine sends them in (`dap_handler.load_flow` sends
    # `ct/updated-flow` and then responds). Delivering here — after the read
    # loop has returned, never from inside it — is what keeps a handler that
    # issues a request of its own from re-entering a half-read stream.
    # A nested send leaves delivery to the active outer dispatcher, so its
    # newer events cannot overtake older events in that dispatcher's batch.
    b.deliverPendingEvents()
    var fut = newFuture[JsonNode]("DapStdioBackend.send")
    fut.complete(resp)
    return fut

  let onEventProc = proc(handler: EventHandler) =
    if not b.closed:
      b.eventHandlers.add(handler)

  let disconnectProc = proc() =
    # A MOVE IN FLIGHT IS NOT WAITED FOR: the engine answers in order, so a
    # `disconnect` sent behind a long `continue` would hold the teardown until
    # the move landed. The child is ended instead (`close`, `stalled`).
    if b.moveSeq > 0 and b.moveResponse.isNil or b.pendingAnswers.len > 0:
      b.stalled = true
    else:
      try:
        discard b.sendDapRequest("disconnect")
      except:
        discard
    b.close()

  BackendService(
    sendProc: sendProc,
    onEventProc: onEventProc,
    disconnectProc: disconnectProc,
    setRoutingThreadIdProc: proc(threadId: int) =
      b.routingThreadId = threadId,
  )
