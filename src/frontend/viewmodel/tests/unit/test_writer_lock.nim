## `platform/writer_lock.nim`: the lock name, the no-Web-Locks value and the
## in-process mutex the project store takes its writer role under when the
## host has no Web Locks.
##
## The store's own suite (`test_project_store.nim`) holds the store to one
## writer per project under both mechanisms. This suite holds the mutex to the
## three properties that suite relies on without being able to see: an
## uncontended holder answers inline, so the store still answers inline over
## `memory_volume` on every backend; contended holders run one at a time in the
## order they asked; and no failure leaves the mutex locked.
##
## The ordering case is native-only, for the reason `test_project_store.nim`
## gives: a holder that waits is a pending future, and on JS that is a promise
## settled on V8's microtask queue, which a synchronous case cannot drain.

import std/[unittest, strutils]

import ../../platform/outcome
import ../../platform/writer_lock

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  var captured: PlatformOutcome[T]
  var settled = false
  proc onValue(value: PlatformOutcome[T]) =
    captured = value
    settled = true
  proc onFailure(message: string) =
    captured = failed[T](pkTransport, "the future failed", message)
    settled = true
  future.onComplete(onValue, onFailure)
  drainPlatformCallbacks()
  doAssert settled, "a writer-lock future never settled"
  captured

suite "the project's lock name and a host without Web Locks":

  test "the lock is named for the project":
    check projectLockName("p1") == "noir-studio/project/p1"
    check projectLockName("abc").startsWith(projectLockPrefix)

  test "no Web Locks is a value that says so, and refuses by name":
    let locks = noWebLocks("this test host has none")
    check not locks.available
    check "this test host has none" in locks.description
    let asked = awaitOutcome(locks.request(projectLockName("p1"), false))
    check not asked.ok
    check asked.error.kind == pkNotSupported
    let released = awaitOutcome(locks.release(projectLockName("p1")))
    check not released.ok
    check released.error.kind == pkNotSupported

suite "the in-process mutex":

  test "every store of the process shares one mutex":
    check processStoreMutex() == processStoreMutex()
    check not processStoreMutex().isNil

  test "an uncontended holder answers inline and leaves the mutex free":
    let mutex = newStoreMutex()
    var ran = false
    let answer = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
      ran = true
      resolvedOk(7))
    # Before any draining: the body has run and handed the mutex on.
    check ran
    check not mutex.isLocked
    check awaitOutcome(answer).value == 7

  test "a failed outcome hands the mutex on":
    let mutex = newStoreMutex()
    let answer = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
      resolvedErr[int](pkConflict, "refused"))
    check not mutex.isLocked
    let outcome = awaitOutcome(answer)
    check not outcome.ok
    check outcome.error.kind == pkConflict

  test "a body that raises fails its holder and hands the mutex on":
    let mutex = newStoreMutex()
    let answer = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
      raise newException(ValueError, "the body broke"))
    check not mutex.isLocked
    let outcome = awaitOutcome(answer)
    check not outcome.ok
    check outcome.error.kind == pkFailed
    check "the body broke" in outcome.error.detail
    # And the next holder runs.
    check awaitOutcome(mutex.serialised(
      proc(): PlatformFuture[PlatformOutcome[int]] = resolvedOk(1))).value == 1

when not defined(js):
  suite "the in-process mutex, contended":

    test "holders run one at a time, in the order they asked":
      let mutex = newStoreMutex()
      var order: seq[string] = @[]
      let firstDone = newFuture[PlatformOutcome[int]]("the first holder")
      let first = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
        order.add "first"
        firstDone)
      let second = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
        order.add "second"
        resolvedOk(2))
      let third = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
        order.add "third"
        resolvedErr[int](pkConflict, "the third is refused"))
      # The first holder is still running: the others wait, unstarted.
      check order == @["first"]
      check mutex.isLocked
      check mutex.waiting == 2
      check not second.finished
      check not third.finished

      firstDone.complete(succeeded(1))
      drainPlatformCallbacks()
      check order == @["first", "second", "third"]
      check awaitOutcome(first).value == 1
      check awaitOutcome(second).value == 2
      check awaitOutcome(third).error.kind == pkConflict
      check not mutex.isLocked
      check mutex.waiting == 0

    test "a holder whose future fails outright still hands the mutex on":
      let mutex = newStoreMutex()
      let broken = newFuture[PlatformOutcome[int]]("a holder that fails")
      let first = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
        broken)
      let next = mutex.serialised(proc(): PlatformFuture[PlatformOutcome[int]] =
        resolvedOk(5))
      broken.fail(newException(IOError, "the volume went away"))
      drainPlatformCallbacks()
      let failedFirst = awaitOutcome(first)
      check not failedFirst.ok
      check failedFirst.error.kind == pkTransport
      check awaitOutcome(next).value == 5
      check not mutex.isLocked
