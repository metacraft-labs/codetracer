## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header.
##
## app/layout/drop_overlay_leaf.nim — Pure, relocation-free leaf geometry helper
## for TUI docking-pane drop-overlay placement (`binding.halfOf`,
## `shell.frameOverlaysOf`).
##
## Compatible with `linux-x86_64-elf-direct-hcr-v1`: `ct_drop_overlay_split_rect`
## is a pure C-ABI leaf with `{.exportc, noinline.}` and zero runtime/PLT calls
## (zero ELF relocations when compiled with `--checks:off --stackTrace:off
## --lineTrace:off --opt:speed`), so a live Reprobuild HCR session can hot-swap
## drop-overlay coordinates inside a running `codetracer-tui` process.

import ct_docking_layout/layout_model
import ./cells

const
  DropOverlaySplitSymbol* = "ct_drop_overlay_split_rect"
    ## Stable ELF symbol name for `hcr_patch_driver --target-symbol`.

{.push checks: off, stackTrace: off, lineTrace: off, boundChecks: off,
       overflowChecks: off, nilChecks: off.}

proc ctDropOverlaySplitRect*(col, row, width, height, sideCode: cint;
                             outCol, outRow, outWidth, outHeight: ptr cint): cint
    {.exportc: "ct_drop_overlay_split_rect", cdecl, noinline.} =
  ## Compute the split-half drop-overlay rectangle for a target pane rect
  ## `(col, row, width, height)` and edge `sideCode`:
  ##   0 = leLeft, 1 = leRight, 2 = leTop, 3 = leBottom.
  ## Returns 1 when non-empty, 0 when empty (writing all zeros).
  ## Pure arithmetic leaf: zero external calls, zero ELF relocations.
  if width <= 0 or height <= 0:
    outCol[] = 0
    outRow[] = 0
    outWidth[] = 0
    outHeight[] = 0
    return 0
  if sideCode == 0:
    # Left half: odd cell goes to the named side.
    outCol[] = col
    outRow[] = row
    outWidth[] = (width + 1) shr 1
    outHeight[] = height
  elif sideCode == 1:
    # Right half: align flush with the target pane's right edge & split divider.
    let w = (width + 1) shr 1
    outCol[] = col + width - w
    outRow[] = row
    outWidth[] = w
    outHeight[] = height
  elif sideCode == 2:
    # Top half
    outCol[] = col
    outRow[] = row
    outWidth[] = width
    outHeight[] = (height + 1) shr 1
  else:
    # Bottom half
    let h = (height + 1) shr 1
    outCol[] = col
    outRow[] = row + height - h
    outWidth[] = width
    outHeight[] = h
  1

{.pop.}

proc sideCodeOf*(side: LayoutEdge): cint =
  case side
  of leLeft: 0'i32
  of leRight: 1'i32
  of leTop: 2'i32
  of leBottom: 3'i32

proc computeDropOverlayRect*(area: CellArea; side: LayoutEdge): CellArea =
  ## Safe Nim wrapper over the HCR-patchable `ct_drop_overlay_split_rect` leaf.
  var oc, orow, ow, oh: cint
  if ctDropOverlaySplitRect(cint(area.col), cint(area.row),
                            cint(area.width), cint(area.height),
                            sideCodeOf(side),
                            addr oc, addr orow, addr ow, addr oh) == 0:
    return CellArea()
  CellArea(col: int(oc), row: int(orow), width: int(ow), height: int(oh))
