## viewmodel/backend/dap_errors.nim — the two ways a DAP read ends that are
## not the peer's answer: it went quiet, or the user asked the read to stop.
##
## `DapStdioBackend` (`stdio_backend.nim`, native only) raises them and
## re-exports this module, so every `except DapStalledError` there is
## unchanged. They live here, with no imports, because a caller's tests raise
## them through `MockBackendService` too, and that must compile on every
## backend: `stdio_backend` needs `std/osproc` and a `Thread`, which neither
## JavaScript nor the `--threads:off` wasm32 build has.

type
  DapStalledError* = object of CatchableError
    ## The peer stopped answering and the clock ran out.
    ##
    ## A DISTINCT TYPE rather than an ``IOError``, because "the adapter died",
    ## "the adapter refused" and "the adapter went quiet" are three different
    ## reports and only the last of them is this one.

  DapInterruptedError* = object of CatchableError
    ## The user asked for the read to stop.  Not a failure of the peer.
