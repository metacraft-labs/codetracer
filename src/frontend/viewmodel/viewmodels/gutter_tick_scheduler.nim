## viewmodels/gutter_tick_scheduler.nim — the ONE timer that drives a
## `GutterServicesVM` for a front-end whose loop is a timer API (the Desktop's
## `setTimeout`) rather than a frame loop (CTFEAT-M5 / GS-AREQ2).
##
## THE RULE. The timer is always armed for the VM's earliest pending deadline
## (`GutterServicesVM.nextDeadlineMs`: the VCS debounce, the LSP diagnostics
## and code-action debounces, the folding rescan, a held version-less
## diagnostics batch), and re-armed after every tick, every edit, every cursor
## move and every provider answer. Arming never replaces a timer that is due
## EARLIER than the new deadline, and replaces one due later.
##
## WHY IT IS A MODULE OF ITS OWN. The first Desktop bridge kept one timer and
## re-armed it with a fixed delay per event: an edit asked for 125 ms, the
## cursor move Monaco fires right after every keystroke asked for 85 ms and
## cleared the first, and at 85 ms nothing was due yet — so after typing
## stopped no re-diff, no LSP refresh and no fold rescan ever ran. Rules about
## timers are only checkable when the timer is injected: this module takes the
## clock and the timer functions as procs, so the C suite drives it on a
## simulated clock and the JS suite on the real `setTimeout`
## (`tests/unit/test_gutter_services_rework.nim` on a simulated clock,
## `tests/unit/test_gutter_desktop_js.nim` on `setTimeout`).
##
## Pure Nim (C and JS backends).

import ./gutter_services_vm

type
  TimerStart* = proc(cb: proc() {.closure.}; delayMs: int): int {.closure.}
    ## Start a one-shot timer, answering a non-zero handle.
  TimerCancel* = proc(handle: int) {.closure.}
  ClockMs* = proc(): int64 {.closure.}

  GutterTickScheduler* = ref object
    vm*: GutterServicesVM
    startTimer: TimerStart
    cancelTimer: TimerCancel
    now: ClockMs
    timer: int
    timerDueMs*: int64
      ## The deadline the armed timer serves (-1: none armed).
    beforeTick*: proc() {.closure.}
      ## Runs before each tick (a front-end syncs its settings here).
    afterTick*: proc() {.closure.}
      ## Runs after each tick (a front-end pushes its snapshot here).
    ticks*: int
    disposed*: bool

proc newGutterTickScheduler*(vm: GutterServicesVM; startTimer: TimerStart;
                             cancelTimer: TimerCancel;
                             now: ClockMs): GutterTickScheduler =
  GutterTickScheduler(vm: vm, startTimer: startTimer, cancelTimer: cancelTimer,
                      now: now, timerDueMs: -1)

proc arm*(s: GutterTickScheduler)

proc fire(s: GutterTickScheduler) =
  s.timer = 0
  s.timerDueMs = -1
  if s.disposed or s.vm.isNil: return
  if not s.beforeTick.isNil: s.beforeTick()
  s.vm.tick(s.now())
  inc s.ticks
  if not s.afterTick.isNil: s.afterTick()
  s.arm()

proc arm*(s: GutterTickScheduler) =
  ## Make sure a timer is due at the VM's earliest deadline. Call after
  ## anything that can move a deadline: an edit, a cursor move, a provider's
  ## answer, a settings change.
  if s.isNil or s.disposed or s.vm.isNil: return
  let due = s.vm.nextDeadlineMs()
  if due < 0:
    return
  if s.timer != 0 and s.timerDueMs >= 0 and s.timerDueMs <= due:
    # The armed timer comes first; it re-arms for this one when it fires.
    return
  if s.timer != 0:
    s.cancelTimer(s.timer)
    s.timer = 0
  let delay = max(0, int(due - s.now())) + 1
  s.timerDueMs = due
  let sched = s
  s.timer = s.startTimer(proc() = sched.fire(), delay)

proc dispose*(s: GutterTickScheduler) =
  ## Cancel the armed timer; nothing ticks afterwards.
  if s.isNil or s.disposed: return
  s.disposed = true
  if s.timer != 0:
    s.cancelTimer(s.timer)
    s.timer = 0
  s.timerDueMs = -1

proc armed*(s: GutterTickScheduler): bool =
  not s.isNil and s.timer != 0
