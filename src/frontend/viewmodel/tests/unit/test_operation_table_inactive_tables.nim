## test_operation_table_inactive_tables.nim -- the walk from a resolved
## operation name to the procedure that performs it
## (`viewmodel/input/operation_table`), on the C and JS backends.
##
## A front-end publishes its operations in tables, innermost first: an
## overlay's before the focused pane's, the pane's before the session's. An
## overlay's table is active only while the overlay is open, a pane's only
## while the pane has the focus, and a table that is not active is passed
## over. What is pinned, a behaviour that a mutation of the module once got
## past: an operation held by a table that is not active is never run from
## it, nor refused by it; the walk goes on to the next active table, and with
## none holding the operation the call is absent.
##
## No mocks: the tables, the hub and `invoke` are the module's own; each
## procedure records that it ran.

import std/unittest

import ../../input/operation_table

type
  Ran = object
    ## The dispatch's context: which tables' procedures ran, in order.
    by: seq[string]

proc recording(owner: string): OperationAction[int, Ran] =
  ## A procedure that performs the call and records `owner` as having run it.
  result = proc(call: OperationCall[int]; ran: var Ran): bool =
    ran.by.add owner
    true

proc call(name: string): OperationCall[int] =
  OperationCall[int](name: name)

suite "a table that is not active is passed over":
  test "an operation held only by a closed overlay is absent, and does not run":
    let hub = newOperationHub[int, Ran]()
    var open = false
    let overlay = newOperationTable[int, Ran]("overlay", proc(): bool = open)
    overlay.bindOp("list.activate", recording("overlay"))
    hub.add overlay
    var ran = Ran()
    let closed = hub.invoke(call("list.activate"), ran)
    check closed.kind == oiAbsent
    check closed.table == ""
    check ran.by.len == 0
    # CONTROL: the same table, once its overlay is open, runs it.
    open = true
    let opened = hub.invoke(call("list.activate"), ran)
    check opened.kind == oiRan
    check opened.table == "overlay"
    check ran.by == @["overlay"]

  test "an unfocused pane's table is passed over for the session's":
    let hub = newOperationHub[int, Ran]()
    let pane = newOperationTable[int, Ran]("pane:calltrace", proc(): bool = false)
    pane.bindOp("list.copy", recording("pane:calltrace"))
    let session = newOperationTable[int, Ran]("session")
    session.bindOp("list.copy", recording("session"))
    hub.add pane
    hub.add session
    var ran = Ran()
    let r = hub.invoke(call("list.copy"), ran)
    check r.kind == oiRan
    check r.table == "session"
    check ran.by == @["session"]

  test "a closed overlay's disabled entry does not refuse the operation":
    let hub = newOperationHub[int, Ran]()
    let overlay = newOperationTable[int, Ran]("overlay", proc(): bool = false)
    overlay.bindOp("debugger.step-over", recording("overlay"),
                   proc(): Enablement = operationDisabled("the overlay is busy"))
    let session = newOperationTable[int, Ran]("session")
    session.bindOp("debugger.step-over", recording("session"))
    hub.add overlay
    hub.add session
    var ran = Ran()
    let r = hub.invoke(call("debugger.step-over"), ran)
    check r.kind == oiRan
    check r.table == "session"
    check r.reason == ""
    check ran.by == @["session"]
    # What a menu shows for it agrees: enabled, from the active table.
    check hub.enablementOf("debugger.step-over").enabled
