## gpui/abs_box.nim -- an absolutely placed box in the GPUI window's element
## tree, at a rectangle in window pixels: what the caption bar, the panes'
## overlays and the components drawn into them (the inbox group) place their
## parts with.

import isonim_gpui/renderer
import ./window_geometry

proc absBox*(r: GpuiRenderer; rect: PxRect; bg = ""): GpuiElement =
  ## A row box at `rect` (at least one pixel each way), its children centred
  ## on the cross axis; `bg` fills it when not empty.
  result = r.createElement("div")
  r.setStyle(result, "position", "absolute")
  r.setStyle(result, "left", $rect.x & "px")
  r.setStyle(result, "top", $rect.y & "px")
  r.setStyle(result, "width", $max(1, rect.w) & "px")
  r.setStyle(result, "height", $max(1, rect.h) & "px")
  r.setStyle(result, "flex-direction", "row")
  r.setStyle(result, "items", "center")
  if bg.len > 0:
    r.setStyle(result, "background-color", bg)
