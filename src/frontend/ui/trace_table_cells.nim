## The columns of the results table under a tracepoint or log point.
##
## Kept apart from `ui/trace.nim` so the column definitions can be compiled
## and driven on their own: `trace.nim` reaches `ui_imports` and, through it,
## isonim, which the renderer HTML-sink suite (`tests/html_sinks_probe.nim`)
## deliberately does not require. This module imports only `std/jsffi` and
## the shared escaper, and is what that suite installs on a real DataTables
## instance.
##
## ## ONE TEXT RENDERER FOR EVERY COLUMN
##
## Every column renders through `traceTableTextRender`, so each cell shows its
## text exactly (https://datatables.net/reference/option/columns.render). A
## row's `content` is the tracepoint's output as the backend built it:
## `name=value` for each logged expression, or `<error: message>`, with the
## names, the values and the error text all taken from the recording
## (Event-Log-Pane.md: every cell built from recorded data is shown as text,
## exactly as the program wrote it). `traceTableTextRender` HTML-escapes the
## cell's data once before DataTables receives it.

import std/jsffi
import ../../common/html_text

proc jsString(value: JsObject): cstring {.importjs: "String(#)".}

proc traceTableCellText*(data: JsObject): string =
  ## What a cell says, as text: the row's field, or nothing when the row has
  ## no such field. `String(...)` because the tick column's field is a number
  ## and the content column's a string.
  if data.isNil or data.isUndefined: ""
  else: $jsString(data)

proc traceTableTextRender*(data: JsObject; kind: JsObject; row: JsObject): cstring =
  ## The DataTables `render` callback of every column of the table.
  ##
  ## Escaped for every `kind` (`display`, `filter`, `sort`, `type`): the
  ## table is `serverSide`, so DataTables never filters or sorts on what
  ## this returns; the backend does, on the recorded text.
  cstring(escapeHtmlText(traceTableCellText(data)))

proc traceTableColumns*(): seq[JsObject] =
  ## The table's two columns. A new column is added here, with the same
  ## `render`; `htmlSinks.test.mjs` fails a column that has none.
  @[
    JsObject{
      className: cstring"direct-location-rr-ticks",
      data: cstring"directLocationRRTicks",
      render: traceTableTextRender,
    },
    JsObject{
      className: cstring"trace-values",
      data: cstring"content",
      render: traceTableTextRender,
    }
  ]
