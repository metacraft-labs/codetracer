## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI.
##
## host/tui_hcr.nim — Gated Native Leaf-HCR (`HmrRoot` / `repro_hcr_agent` /
## `pumpReload`) bridge for `codetracer-tui`.
##
## Compile with `-d:codetracerTuiHcr -d:isonimHmr -d:reprobuildHcr` (plus the
## patchable sled flags in `isonim-tui/docs/native-hot-reload.md`) to activate
## synchronized live hot-code reload polling in `main.nim`'s event loops.
##
## Without `-d:codetracerTuiHcr`, every proc compiles to a zero-overhead no-op
## and zero `rb_hcr_*` symbols appear in the shipped binary.

when defined(codetracerTuiHcr):
  import std/os
  import isonim/native/hmr
  import ../app/layout/drop_overlay_leaf

  when defined(reprobuildHcr):
    type
      ReproHcrAgentSymbol {.importc: "repro_hcr_agent_symbol",
                            header: "repro_hcr_agent.h".} = object
        name: cstring
        address: pointer

    proc reproHcrAgentDefaultSupportProfile(): cstring
      {.importc: "repro_hcr_agent_default_support_profile",
        header: "repro_hcr_agent.h".}

    proc reproHcrAgentStartPollingFromEnv(supportProfile: cstring;
                                          symbols: ptr ReproHcrAgentSymbol;
                                          symbolCount: csize_t): cint
      {.importc: "repro_hcr_agent_start_polling_from_env",
        header: "repro_hcr_agent.h".}

    proc reproHcrAgentPollNonblocking(): cint
      {.importc: "repro_hcr_agent_poll_nonblocking",
        header: "repro_hcr_agent.h".}

    proc reproHcrAgentSetSynchronizedMode(enabled: cint)
      {.importc: "repro_hcr_agent_set_synchronized_mode",
        header: "repro_hcr_agent.h".}

  type
    TuiHcrHost* = ref object
      root*: HmrRoot
      reloadCount*: int
      pollingStarted*: bool
      when defined(reprobuildHcr):
        symbols: array[1, ReproHcrAgentSymbol]

  proc startTuiHcr*(): TuiHcrHost =
    let host = TuiHcrHost()
    when defined(reprobuildHcr):
      reproHcrAgentSetSynchronizedMode(1)
    host.root = newHmrRoot(proc() =
      inc host.reloadCount)
    host.root.start()
    when defined(reprobuildHcr):
      if getEnv("REPRO_HCR_AGENT_SOCKET").len > 0:
        host.symbols[0].name = DropOverlaySplitSymbol.cstring
        host.symbols[0].address = cast[pointer](ctDropOverlaySplitRect)
        let rc = reproHcrAgentStartPollingFromEnv(
          reproHcrAgentDefaultSupportProfile(),
          addr host.symbols[0], 1.csize_t)
        host.pollingStarted = (rc == 0)
    host

  proc pumpTuiHcr*(host: TuiHcrHost): bool =
    ## Poll synchronized Reprobuild HCR agent on the TUI frame thread.
    ## Returns `true` when a hot patch applied and the frame should repaint.
    if host.isNil or host.root.isNil:
      return false
    when defined(reprobuildHcr):
      if host.pollingStarted:
        discard reproHcrAgentPollNonblocking()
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
