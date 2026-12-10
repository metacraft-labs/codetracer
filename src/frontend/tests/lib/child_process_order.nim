## child_process_order.nim
##
## WHETHER CHILD PROCESSES RAN SIDE BY SIDE, FROM NODE'S OWN EVENTS.
##
## Some renderer suites hold a reader to starting its git processes together
## rather than one after the other: `git_cli_refresh_snapshot_test.nim`
## (`readRefreshSnapshot`'s status and log) and `vcs_panel_reload_test.nim`
## (each round of `readPanelReload`). Neither a duration nor a count of
## event-loop ticks during the reads can tell the two apart on every host:
## both grow with how long the host takes to start and run a process, so on a
## busy host, or one where starting git is slow, reads side by side take as
## long as reads in turn take on an idle one.
##
## The order of node's own events can. A child process emits `spawn` once it
## is running and `close` once it has exited and its output streams have
## closed (https://nodejs.org/api/child_process.html#event-spawn,
## https://nodejs.org/api/child_process.html#event-close), and the readers
## above answer a read at its child's `close`
## (`node_certificate_host.ctContentIdSpawnAsync`).
##
##   * Children started in one synchronous turn all emit `spawn` before any
##     of them can emit `close`: node emits `spawn` on the next tick, and a
##     `close` needs the event loop to see a child end, which it cannot do
##     before that turn and its ticks are over. Started together, N children
##     leave N `spawn`s and then N `close`s, however fast or slow the host.
##   * A child started in answer to another's `close` emits its `spawn` after
##     that `close`. Started in turn, they leave `spawn`, `close`, `spawn`,
##     `close`, ...
##
## So the order follows from what the reader did, not from timing, and an
## exact comparison with `sideBySide` or `oneAfterAnother` cannot flake.
##
## `recordChildProcesses` replaces `require('child_process').spawn` until
## `stopRecording`. The replacement calls the real `spawn` with the same
## arguments and returns its child, after adding a listener for each of the
## two events, so the code under test gets the child it would have got. The
## listeners are added before the caller has the child, so they run before
## any the caller adds: a `close` is recorded before the code under test
## learns of it, and so before anything it starts in answer. Only children
## launched through that function while the recording is open are recorded.
## The readers above launch every child there (`ctContentIdSpawnAsync`), and
## `execFileSync` / `spawnSync` do not go through it, so a reader that waited
## for git leaves no events at all.
##
## `childProcessOrderControl` runs both shapes with short `node` children
## under a recording, so a suite can show that its recording tells them apart
## on the host it runs on.
##
## Node only: the suites that import this run under node (`jsdom-run.mjs`).

import std/[asyncjs, jsffi]

{.emit: """
// `recordChildProcesses` in JavaScript (see the module comment). Answers
// the function that ends the recording.
function ctRecordChildProcesses() {
  var childProcess = require('child_process');
  var original = childProcess.spawn;
  var events = [];
  var open = true;
  function recordingSpawn() {
    var child = original.apply(this, arguments);
    if (open) {
      child.on('spawn', function () { events.push('spawn'); });
      child.on('close', function () { events.push('close'); });
    }
    return child;
  }
  childProcess.spawn = recordingSpawn;
  return function stopRecording() {
    open = false;
    // Put back only while it is still this recording's: whatever replaced
    // it since would otherwise lose its own replacement.
    if (childProcess.spawn === recordingSpawn) {
      childProcess.spawn = original;
    }
    return events.slice();
  };
}
""".}

proc ctRecordChildProcesses(): JsObject {.importjs: "ctRecordChildProcesses()".}
proc callNoArguments(function: JsObject): JsObject {.importjs: "#()".}
proc spawnShortChild(closed: proc()) {.importjs:
  "require('child_process').spawn(process.execPath, ['-e', ''], {stdio: 'ignore'}).on('close', #)".}
  ## A `node` that exits at once, launched through `child_process.spawn` as
  ## the readers launch git; `closed` runs at its `close`.
proc setTimeoutMs(callback: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

type
  ChildProcessRecording* = ref object
    ## An open recording of the children launched through
    ## `child_process.spawn`; `stopRecording` reads what it saw.
    stop: JsObject

proc recordChildProcesses*(): ChildProcessRecording =
  ## Start recording the `spawn` and `close` events of every child launched
  ## through `require('child_process').spawn` from now until
  ## `stopRecording`.
  ChildProcessRecording(stop: ctRecordChildProcesses())

proc stopRecording*(recording: ChildProcessRecording): seq[string] =
  ## Put back the `spawn` the recording replaced and answer the events its
  ## children emitted so far, in the order node emitted them: `"spawn"` and
  ## `"close"`. Call it once the reads under test have answered: a read
  ## answers at its child's `close`, so by then its events are all in.
  let events = callNoArguments(recording.stop)
  for index in 0 ..< events.length.to(int):
    result.add $events[index].to(cstring)

proc sideBySide*(count: int): seq[string] =
  ## The order `count` children leave when every one started before any
  ## closed: `count` times `"spawn"`, then `count` times `"close"`.
  for _ in 0 ..< count: result.add "spawn"
  for _ in 0 ..< count: result.add "close"

proc oneAfterAnother*(count: int): seq[string] =
  ## The order `count` children leave when each started once the one before
  ## it had closed: `"spawn"`, `"close"`, `count` times.
  for _ in 0 ..< count:
    result.add "spawn"
    result.add "close"

proc pause(ms: int): Future[void] =
  newPromise(proc(resolve: proc()) = setTimeoutMs(resolve, ms))

proc childProcessOrderControl*(): Future[tuple[together, inTurn: seq[string]]]
    {.async.} =
  ## Both shapes, each under its own recording: two short children started
  ## in one turn (`together`), and two where the second is started in the
  ## first's `close` (`inTurn`). On any host the first is `sideBySide(2)` and
  ## the second `oneAfterAnother(2)`; a suite that checks both shows that
  ## its recording of a reader can tell the reader's two shapes apart. Waits
  ## at most about five seconds for each pair, and answers what it saw by
  ## then.
  var closed = 0
  let together = recordChildProcesses()
  spawnShortChild(proc() = inc closed)
  spawnShortChild(proc() = inc closed)
  for _ in 0 ..< 500:
    if closed >= 2: break
    await pause(10)
  let togetherOrder = together.stopRecording()

  closed = 0
  let inTurn = recordChildProcesses()
  spawnShortChild(proc() =
    inc closed
    spawnShortChild(proc() = inc closed))
  for _ in 0 ..< 500:
    if closed >= 2: break
    await pause(10)
  let inTurnOrder = inTurn.stopRecording()
  return (together: togetherOrder, inTurn: inTurnOrder)
