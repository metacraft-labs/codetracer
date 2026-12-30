## ``ct trace`` post-processing subcommands.
##
## P7.1 adds user-facing ``ct trace extract-gfx`` and
## ``ct trace export --portable`` subcommands that forward to the
## internal recorder binary (``ct-mcr``).  The book sweep referenced
## in P7.1 replaces every direct ``ct-mcr`` invocation with the
## corresponding ``ct trace ...`` call, so the user surface stays
## minimal and the recorder binary stays an implementation detail.
##
## The discovery logic is the same one used by ``mcr_enrichment.nim``
## for upload-time enrichment: env var → sibling-of-ct → PATH.

import ../utilities/ct_output
import ../../common/tool_lookup
import std/[ os, osproc ]

import ../online_sharing/mcr_enrichment
import ../../common/trace_index
import ctfs_sources

proc ownContainer*(tracePath: string; test = false): bool =
  ## Whether `tracePath`, links resolved, is the container of a recording
  ## the record command registered on this machine
  ## (`trace_index.ownContainerIdAt`): the folder it is in is that
  ## recording's, it is the container found there, and it holds the id the
  ## container held when the recording was registered.
  let resolved =
    try: expandFilename(tracePath)
    except OSError: return false
  let folder = if dirExists(resolved): resolved else: resolved.parentDir
  let id = ownContainerIdAt(folder, test)
  if id.len == 0:
    return false
  let container = findCtFileInFolder(folder)
  if container.len == 0:
    return false
  let realContainer =
    try: expandFilename(container)
    except OSError: return false
  if not dirExists(resolved) and realContainer != resolved:
    return false
  try:
    readCtfsMetaDat(realContainer).recordingId == id
  except CatchableError:
    false

proc ctMcrOrError(): string =
  ## Locate ``ct-mcr`` or return "" — callers print a guidance line.
  findCtMcrBinary()

proc traceExtractGfxCommand*(tracePath: string, outputDir: string): int =
  ## ``ct trace extract-gfx -o <out-dir> <trace>``.  Forwards to
  ## ``ct-mcr extract-gfx``.  Returns the child's exit code so the
  ## caller can ``quit()`` with it directly.
  if tracePath.len == 0:
    outputLine "error: ct trace extract-gfx requires a trace path"
    return 1
  if outputDir.len == 0:
    outputLine "error: ct trace extract-gfx requires -o <output-dir>"
    return 1

  let ctMcr = ctMcrOrError()
  if ctMcr.len == 0:
    outputLine "error: ct-mcr binary not found."
    outputLine "  Set CODETRACER_CT_MCR_CMD to its absolute path, "
    outputLine "  drop it next to ct, or install it on PATH."
    return 1

  let args = @["extract-gfx", "-o", outputDir, tracePath]
  let process = startProcess(
    resolvedTool(ctMcr),
    args = args,
    options = {poParentStreams})
  return waitForExit(process)

proc traceExportCommand*(
    tracePath: string,
    output: string,
    portable: bool): int =
  ## ``ct trace export --portable -o <out.ct> <trace>``.  Today the
  ## only supported export shape is ``--portable``; the dispatcher
  ## rejects an export call without it so the user is not silently
  ## handed a no-op.  Forwards to ``ct-mcr export``.
  if tracePath.len == 0:
    outputLine "error: ct trace export requires a trace path"
    return 1
  if output.len == 0:
    outputLine "error: ct trace export requires -o <output>"
    return 1
  if not portable:
    outputLine "error: ct trace export currently requires --portable."
    outputLine "  Non-portable export shapes will be added in a future change."
    return 1

  # The export adds the program files the recording names, read from this
  # machine: only for a recording the record command registered here.
  if not ownContainer(tracePath):
    outputLine "error: ct trace export --portable exports only a recording made " &
      "by ct record on this machine."
    outputLine "  Record the program again with this version of ct to export it."
    return 1

  let ctMcr = ctMcrOrError()
  if ctMcr.len == 0:
    outputLine "error: ct-mcr binary not found."
    outputLine "  Set CODETRACER_CT_MCR_CMD to its absolute path, "
    outputLine "  drop it next to ct, or install it on PATH."
    return 1

  let args = @["export", "--portable", "-o", output, expandFilename(tracePath)]
  let process = startProcess(
    resolvedTool(ctMcr),
    args = args,
    options = {poParentStreams})
  return waitForExit(process)

proc traceOmniscientPrepCommand*(tracePath: string, mode: string): int =
  ## ``ct trace omniscient-prep <trace> --mode <mode>``. Forwards to
  ## ``ct-mcr omniscient-prep`` so backend-specific artifact production
  ## remains owned by the recorder component.
  if tracePath.len == 0:
    outputLine "error: ct trace omniscient-prep requires a trace path"
    return 1
  if mode.len == 0:
    outputLine "error: ct trace omniscient-prep requires --mode"
    return 1

  let ctMcr = ctMcrOrError()
  if ctMcr.len == 0:
    outputLine "error: ct-mcr binary not found."
    outputLine "  Set CODETRACER_CT_MCR_CMD to its absolute path, "
    outputLine "  drop it next to ct, or install it on PATH."
    return 1

  let args = @["omniscient-prep", tracePath, "--mode", mode]
  let process = startProcess(
    resolvedTool(ctMcr),
    args = args,
    options = {poParentStreams})
  return waitForExit(process)
