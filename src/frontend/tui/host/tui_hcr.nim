## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI.
##
## host/tui_hcr.nim — Gated Native Leaf-HCR (`HmrRoot` / `pumpReload`) bridge
## for `codetracer-tui`.
##
## Compile with `-d:codetracerTuiHcr -d:isonimHmr -d:reprobuildHcr` (plus the
## patchable sled flags in `isonim-tui/docs/native-hot-reload.md`) to activate
## synchronized live hot-code reload polling in `main.nim`'s event loops.
##
## Without `-d:codetracerTuiHcr`, every proc compiles to a zero-overhead no-op
## and zero `rb_hcr_*` symbols appear in the shipped binary.

when defined(codetracerTuiHcr):
  import isonim/native/hmr

  type
    TuiHcrHost* = ref object
      root*: HmrRoot
      reloadCount*: int

  proc startTuiHcr*(): TuiHcrHost =
    let host = TuiHcrHost()
    host.root = newHmrRoot(proc() =
      inc host.reloadCount)
    host.root.start()
    host

  proc pumpTuiHcr*(host: TuiHcrHost): bool =
    ## Poll synchronized Reprobuild HCR agent on the TUI frame thread.
    ## Returns `true` when a hot patch applied and the frame should repaint.
    if host.isNil or host.root.isNil:
      return false
    let before = host.reloadCount
    let pumped = host.root.pumpReload()
    pumped or (host.reloadCount != before)

  proc stopTuiHcr*(host: TuiHcrHost) =
    if not host.isNil and not host.root.isNil:
      host.root.stop()
else:
  type
    TuiHcrHost* = object

  proc startTuiHcr*(): TuiHcrHost = TuiHcrHost()
  proc pumpTuiHcr*(host: TuiHcrHost): bool = false
  proc stopTuiHcr*(host: TuiHcrHost) = discard
