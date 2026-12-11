## The scrubber's queue forgets a waiting target once a newer step has gone
## out directly (`sdk/scrub_queue`).
##
## A drag asks for positions faster than the engine answers, so the queue
## keeps one target waiting behind the seek in flight. When the answer frees
## the slot, there is a gap before the deferred send (`drain`) runs, and a
## pointer move in that gap is sent straight out by `request`. That direct
## send is now the newest position, so the target that was waiting is a
## position the pointer has already left: it must be dropped, not sent later.
## If it is kept, the drag ends on a step the visitor only dragged through.
##
## The existing suite covers this gap only when the release lands on the step
## already in flight, which clears the waiting target by itself. The case
## below is the other ordering, where the pointer stops after the direct send
## and the deferred send runs once that send has been answered. It guards a
## behaviour that a mutation of the module once got past. Pure data: no clock,
## no transport.

import std/unittest

import sdk/scrub_queue

suite "a step sent straight out supersedes the target that was waiting":
  test "the deferred send finds nothing once the direct send has been answered":
    var q: ScrubQueue
    check q.request(26) == 26     # press: nothing in flight, sent at once
    check q.request(104) == 0     # dragged through: waits behind the press
    check q.pending == 104
    q.settled()                   # the press is answered and the slot is free
    # Before the deferred send runs, the pointer reaches 259 and stops there.
    # The slot is free, so 259 goes out at once. `pending` holds a step that
    # has not been sent, and 104 no longer qualifies: 259 is newer.
    check q.request(259) == 259
    check q.pending == 0
    q.settled()                   # 259 is answered
    # The deferred send runs only now. It must not go back to 104.
    check q.drain() == 0
    check q.sent == 259
    check not q.inFlight
