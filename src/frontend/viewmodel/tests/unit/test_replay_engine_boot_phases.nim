## The phase the replay engine's boot reports is the one the worker reached.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob. The subject is
## a state machine over JSON, so both backends run all of it.
##
## `backend/replay_engine_boot.nim` walks the worker through `configure`, one
## `vfs-write` per file and `start`, and a host shows the boot's `phase` as the
## state of the session. Four of its promises, each of which a mutation of the
## module once got past:
##
## * a deployment that declares the engine's glue or wasm with an EMPTY url
##   has no engine to load, so the boot refuses it by name before posting
##   anything, as it refuses a deployment that declares no url at all;
## * the worker's ready answer means the same thing in both spellings it
##   arrives in, with `"type": "worker-status"` and without it;
## * only "ready" completes the start: requests sent on any other status line
##   would reach a dispatcher that is not listening yet;
## * a payload with nothing to write fails when the writes would begin, rather
##   than waiting forever for acknowledgements that cannot come.

import std/[json, strutils, unittest]

import ../../backend/replay_engine_boot
import ../../platform/replay_engine_vfs

const
  GlueUrl = "/assets/db_backend.js"
  EngineUrl = "/assets/db_backend_bg.wasm"
  TracePath = "trace/trace.ct"

proc payloadOf(files: seq[VfsFile]): ReplayVfsPayload =
  ## A payload with no defects, built directly so a case can choose its files
  ## (none included). Its counts say the trace has steps and source text, so
  ## nothing but the file list can make the boot refuse it.
  ReplayVfsPayload(traceFolder: "trace", files: files, steps: 3, calls: 1,
                   sourceViews: 1, defects: @[])

proc oneFilePayload(): ReplayVfsPayload =
  payloadOf(@[VfsFile(path: TracePath, content: ctfsMagic & " container")])

proc deployment(glue = GlueUrl; engine = EngineUrl):
    seq[tuple[id: string, url: string]] =
  @[(id: glueAssetId, url: glue), (id: engineAssetId, url: engine)]

proc startedBoot(): ReplayBoot =
  ## A boot that has written its one file and posted `start`, and now waits
  ## for the worker's "ready". Each case checks it got here before relying
  ## on it.
  var (boot, _) = beginReplayBoot(oneFilePayload(), deployment())
  discard boot.deliver(%*{"type": "wasm-loaded"})
  discard boot.deliver(%*{"type": "vfs-ack", "path": TracePath, "ok": true})
  boot

suite "the replay boot's phase is the one the worker reached":

  test "a glue or engine asset declared with an empty url is refused before anything is posted":
    # An empty url points the worker at nothing, so this deployment has no
    # engine: the boot says so itself instead of posting a `configure` the
    # worker cannot act on.
    for (urls, emptyId) in [(deployment(glue = ""), glueAssetId),
                            (deployment(engine = ""), engineAssetId)]:
      let (boot, messages) = beginReplayBoot(oneFilePayload(), urls)
      check boot.phase == rbpFailed
      check messages.len == 0
      check "no url" in boot.failure
      # Named by its manifest id, so the deployment can be fixed.
      check ("`" & emptyId & "`") in boot.failure

  test "the same payload with both urls declared posts configure":
    # The control: the refusal above is about the empty url, not the payload.
    let (boot, messages) = beginReplayBoot(oneFilePayload(), deployment())
    check boot.phase == rbpConfiguring
    require messages.len == 1
    check messages[0]["moduleUrls"][glueAssetId].getStr == GlueUrl
    check messages[0]["moduleUrls"][engineAssetId].getStr == EngineUrl

  test "a ready answer without a type tag completes the start like the tagged one":
    # `WorkerBackend.deliver` wraps the worker's bare "ready" with a type tag,
    # and the module promises that the untagged {"status": "ready"} means the
    # same, so a host that forwards it as it came still reaches rbpReady.
    var boot = startedBoot()
    require boot.phase == rbpStarting
    # An untagged status that is not "ready" is not progress either...
    let early = boot.deliver(%*{"status": "loading"})
    check early.len == 0
    check boot.phase == rbpStarting
    # ...and the untagged "ready" is.
    let posted = boot.deliver(%*{"status": "ready"})
    check posted.len == 0
    check boot.phase == rbpReady
    check boot.failure.len == 0

  test "a status line other than ready does not complete the start":
    var boot = startedBoot()
    require boot.phase == rbpStarting
    for line in ["loading", "instantiating the engine", "not ready"]:
      let posted = boot.deliver(%*{"type": "worker-status", "status": line})
      check posted.len == 0
      check boot.phase == rbpStarting
    # The control: "ready" itself still completes it, so the boot above was
    # waiting and not stuck.
    discard boot.deliver(%*{"type": "worker-status", "status": "ready"})
    check boot.phase == rbpReady

  test "a payload with nothing to write fails when the writes would begin":
    # Nothing posted is nothing acknowledged, so without this refusal the boot
    # would sit in rbpWriting for good, looking like it was working.
    var (boot, messages) = beginReplayBoot(payloadOf(@[]), deployment())
    check boot.phase == rbpConfiguring
    check messages.len == 1
    let writes = boot.deliver(%*{"type": "wasm-loaded"})
    check writes.len == 0
    check boot.phase == rbpFailed
    check "no files" in boot.failure
    check boot.outstanding == 0
