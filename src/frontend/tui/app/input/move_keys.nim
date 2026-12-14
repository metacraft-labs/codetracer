## tui/app/input/move_keys.nim — the keys the terminal reads while a debugger
## move is in flight.
##
## While a step or a continue is still running, the terminal holds the keys
## typed after it until it lands, and acts on one key at once: the one that
## stops the move where it has got to (`debugger.cancel-move`; pressed again
## with nothing left to drop, the terminal quits). That key is a row of the
## keymap (`overlay_rows`, `Ctrl+C` under every base), resolved here through
## the session's router with the move's table pushed over everything else, so
## a user's `keybindings.json` can move it like any other row.

import codetracer_embed
import ../runtime

const
  CancelMoveOperation* = "debugger.cancel-move"
  MoveLayerOwner = "window"
    ## A pushed layer is active only while its owner is on the scope path;
    ## the window always is. (The overlays' own layers are synced by table,
    ## so this one is left alone.)

proc moveKeyOperation*(rt: TuiRuntime; name: string): string =
  ## The operation key `name` runs while a move is in flight, or "".
  let token = rt.router.pushLayer(MoveInFlightTable, MoveLayerOwner,
                                  "move in flight")
  defer: discard rt.router.popLayer(token)
  let res = rt.probeKey(name)
  if res.kind == erOperation and res.operation == CancelMoveOperation:
    CancelMoveOperation
  else:
    ""
