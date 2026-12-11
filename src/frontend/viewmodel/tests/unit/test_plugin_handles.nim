## test_plugin_handles.nim — `plugin_host/handles.nim`, the per-plugin handle
## table that makes every process and socket a plugin holds attributable to
## it, nameable when it misbehaves, and reclaimable without a restart (§8.1.1;
## `host.reclaim` and `host.handleReport` are its two callers).
##
## The table opens nothing: a caller registers what it already acquired with
## the closure that releases it. So everything the module promises can be
## asserted with counters and closures, on every backend the facade serves:
##
## * handles are numbered from 1 and listed in the order they were opened;
## * a handle is released AT MOST ONCE — a second close answers `false`, runs
##   nothing and counts nothing;
## * `closeAll` walks in REVERSE open order (a stream over a process's stdin
##   is closed before the process), attempts every closer even when one
##   raises, reports each failure with what it was, and says how many it
##   released;
## * `describe` names the plugin and every live handle; `countOf` counts one
##   kind.
##
## That the operating system agrees (no surviving child, no open socket) is a
## different claim, made against `/proc` by `test_plugin_io_sdk.nim`.

import std/[strutils, unittest]

import plugin_host/handles

proc counting(log: ref seq[int]; id: int): proc() {.closure.} =
  ## A closer that records that it ran, and in which order.
  result = proc() = log[].add id

suite "§8.1.1: handles are numbered and listed in open order":

  test "ids count from 1, one per registration, and the table lists them in order":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    let a = t.registerHandle(hkProcess, "git", counting(log, 1))
    let b = t.registerHandle(hkProcessStream, "git stdin", counting(log, 2))
    let c = t.registerHandle(hkSocket, "127.0.0.1:9000", counting(log, 3))
    check a.id == 1
    check b.id == 2
    check c.id == 3
    check t.opened == 3
    check t.liveCount == 3
    var listed: seq[HandleId]
    for h in t.liveHandles(): listed.add h.id
    check listed == @[1, 2, 3]
    check log[].len == 0

  test "a closed handle leaves the listing, and the others keep their order":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    discard t.registerHandle(hkProcess, "git", counting(log, 1))
    let b = t.registerHandle(hkProcessStream, "git stdout", counting(log, 2))
    discard t.registerHandle(hkListener, "/tmp/acme.sock", counting(log, 3))
    check t.close(b)
    var listed: seq[HandleId]
    for h in t.liveHandles(): listed.add h.id
    check listed == @[1, 3]
    check t.liveCount == 2
    check t.opened == 3
    check t.closedCount == 1
    check log[] == @[2]

suite "§8.1.1: a handle is released at most once":

  test "a second close runs nothing, counts nothing and answers false":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    let h = t.registerHandle(hkProcess, "git", counting(log, 1))
    check t.close(h)
    check h.closed
    check not t.close(h)
    check log[] == @[1]
    check t.closedCount == 1
    check t.liveCount == 0

  test "a closer that closes its own handle again does not run twice":
    let t = newHandleTable("acme.a")
    var runs = 0
    var inner = true
    var h: PluginHandle
    h = t.registerHandle(hkProcess, "git", proc() =
      inc runs
      inner = t.close(h))
    check t.close(h)
    check runs == 1
    check not inner
    check t.closedCount == 1

  test "closing nil is a no-op":
    let t = newHandleTable("acme.a")
    check not t.close(nil)
    check t.closedCount == 0

  test "closeAll after a plugin closed some of its own handles releases the rest only":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    let a = t.registerHandle(hkProcess, "git", counting(log, 1))
    discard t.registerHandle(hkSocket, "127.0.0.1:9000", counting(log, 2))
    check t.close(a)
    check t.closeAll() == 1
    check log[] == @[1, 2]
    check t.closedCount == 2
    check t.closeAll() == 0
    check log[] == @[1, 2]

suite "§8.1.1: the deactivation sweep":

  test "closeAll releases in reverse open order and says how many":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    discard t.registerHandle(hkProcess, "git", counting(log, 1))
    discard t.registerHandle(hkProcessStream, "git stdin", counting(log, 2))
    discard t.registerHandle(hkSocket, "127.0.0.1:9000", counting(log, 3))
    check t.closeAll() == 3
    check log[] == @[3, 2, 1]
    check t.liveCount == 0
    check t.liveHandles().len == 0
    check t.closedCount == 3

  test "a closer that raises does not stop the sweep, and is reported with what it was":
    let t = newHandleTable("acme.a")
    let log = new(seq[int])
    discard t.registerHandle(hkProcess, "git", counting(log, 1))
    discard t.registerHandle(hkSocket, "127.0.0.1:9000", proc() =
      raise newException(IOError, "connection reset"))
    discard t.registerHandle(hkListener, "/tmp/acme.sock", counting(log, 3))
    var failures: seq[HandleCloseFailure]
    let released = t.closeAll(failures)
    # Both closers that did not raise ran, the one after the failure included.
    check log[] == @[3, 1]
    check released == 2
    check failures.len == 1
    check failures[0].handle == 2
    check failures[0].kind == hkSocket
    check failures[0].description == "127.0.0.1:9000"
    check failures[0].message == "connection reset"
    # The failing handle is not left behind for a second sweep to retry.
    check t.liveCount == 0
    check t.closeAll() == 0

  test "failures accumulate into the caller's list":
    let t = newHandleTable("acme.a")
    for i in 1 .. 2:
      discard t.registerHandle(hkProcess, "tool" & $i, proc() =
        raise newException(OSError, "kill failed"))
    var failures = @[HandleCloseFailure(handle: 99, message: "earlier")]
    check t.closeAll(failures) == 0
    check failures.len == 3
    check failures[0].handle == 99
    check failures[1].handle == 2
    check failures[2].handle == 1

suite "§8.1.1: a misbehaving plugin is nameable":

  test "describe names the plugin first, then every live handle":
    let t = newHandleTable("acme.a")
    check t.describe() == "plugin 'acme.a' holds no handles"
    let a = t.registerHandle(hkProcess, "git", proc() = discard)
    check t.describe() == "plugin 'acme.a' holds 1 handle(s):\n  #1 process git"
    discard t.registerHandle(hkListener, "/tmp/acme.sock", proc() = discard)
    check t.describe() == "plugin 'acme.a' holds 2 handle(s):\n" &
      "  #1 process git\n  #2 listener /tmp/acme.sock"
    check t.close(a)
    check t.describe() == "plugin 'acme.a' holds 1 handle(s):\n" &
      "  #2 listener /tmp/acme.sock"

  test "countOf counts the live handles of one kind":
    let t = newHandleTable("acme.a")
    let p1 = t.registerHandle(hkProcess, "git", proc() = discard)
    discard t.registerHandle(hkProcess, "make", proc() = discard)
    discard t.registerHandle(hkSocket, "127.0.0.1:9000", proc() = discard)
    check t.countOf(hkProcess) == 2
    check t.countOf(hkSocket) == 1
    check t.countOf(hkListener) == 0
    check t.countOf(hkProcessStream) == 0
    check t.close(p1)
    check t.countOf(hkProcess) == 1

  test "the kinds are reported by the names a user reads":
    check $hkProcess == "process"
    check $hkProcessStream == "process-stream"
    check $hkSocket == "socket"
    check $hkListener == "listener"
    let t = newHandleTable("acme.a")
    discard t.registerHandle(hkProcessStream, "git stdout", proc() = discard)
    check "process-stream git stdout" in t.describe()
