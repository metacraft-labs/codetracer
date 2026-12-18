## src/frontend/tui/ct_md_tui.nim
##
## Standalone ultra-fast (<30 ms cold startup) CodeTracer TUI Rich Document
## Editor + Live Graphical Preview binary (`ct-md-tui`).
##
## Handles `.md`, `.org`, `.adoc`, `.rst`, and `.html` files directly without
## initializing replay-server, DAP, or trace backends.

import std/os
import ./markdown_tui

when isMainModule:
  quit(runMarkdownTuiCli(commandLineParams()))
