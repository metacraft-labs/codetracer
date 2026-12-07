## headless_app/codetracer_panes.nim — CodeTracer's own choices about its
## panes, which the docking-layout core takes as parameters.
##
## The docking-layout core (`layout_model`, `layout_interaction`,
## `auto_hide_hover`, …) is a reusable library: it has APIs, not
## configuration. Every value below is something another product embedding
## that core would choose differently, so it lives here, in CodeTracer's
## ViewModel layer, and every front end (terminal, GPUI, the shared models)
## reads it from here and passes it in.

import ./auto_hide_hover

const
  HoverPreviewDelayMs* = 300'i64
    ## How long the pointer rests on an auto-hide strip label before its pane
    ## previews as an overlay. The desktop's `HOVER_PREVIEW_DELAY_MS`
    ## (`ui/auto_hide.nim`), which every front end matches.
  LeaveDismissDelayMs* = 300'i64
    ## How long a preview overlay survives the pointer leaving the hover zone
    ## (the labels and the overlay together). The desktop's
    ## `MOUSE_LEAVE_DELAY_MS` (`ui/auto_hide_overlay.nim`).

func initCodeTracerAutoHide*(): AutoHideHover =
  ## The auto-hide pointer machine every CodeTracer front end drives, timed
  ## as the desktop is.
  initAutoHideHover(HoverPreviewDelayMs, LeaveDismissDelayMs)
