## src/common/rich_html.nim
##
## Top-level umbrella facade for CodeTracer's shared 4-layer Rich HTML Renderer.
##
## Layer 1: `blessed_dom`, `code_highlight`, `markdown_doc`, `doc_formats`
## Layer 2: `layout_engine`
## Layer 3: `truetype_raster`, `rgba_raster`, `tui_graphics_bridge`,
##          `zgui_adapter`, `gpui_adapter`

import ./rich_html/blessed_dom
import ./rich_html/code_highlight
import ./rich_html/markdown_doc
import ./rich_html/doc_formats
import ./rich_html/layout_engine
import ./rich_html/truetype_raster
import ./rich_html/rgba_raster
import ./rich_html/tui_graphics_bridge
import ./rich_html/zgui_adapter
import ./rich_html/gpui_adapter
import ./rich_html/demo_fixtures

export blessed_dom, code_highlight, markdown_doc, doc_formats,
       layout_engine, truetype_raster, rgba_raster, tui_graphics_bridge,
       zgui_adapter, gpui_adapter, demo_fixtures
